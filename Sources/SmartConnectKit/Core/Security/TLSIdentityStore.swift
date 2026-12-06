import CryptoKit
import Foundation
import Security

/// The Mac's TLS server identity, pinned by the phone through the SHA-256 of the certificate DER.
///
/// `@unchecked Sendable`: `SecIdentity` is an immutable, thread-safe CoreFoundation object that
/// the Security C API does not annotate. This is the one bridging exception in the transport.
public struct TLSIdentity: @unchecked Sendable {
    public let secIdentity: SecIdentity
    public let certificateDER: Data
    /// SHA-256 of `certificateDER` (32 bytes).
    public let fingerprint: Data

    /// Standard base64 (44 chars): QR and invite `fp`.
    public var fingerprintBase64: String { fingerprint.base64EncodedString() }
    /// 64 lowercase hex chars: mDNS TXT `fp`.
    public var fingerprintHex: String { fingerprint.map { String(format: "%02x", $0) }.joined() }
}

/// Generates once, then persists, an RSA-2048 / SHA-256 self-signed certificate and its private
/// key in the user's Keychain. **Never regenerate**: every paired phone pins this fingerprint.
public enum TLSIdentityStore {
    static let label = "SmartConnectMac TLS Identity"
    static let keyTag = Data("com.smartconnectmac.tls.private-key".utf8)

    public static func loadOrCreate(commonName: String) throws(TransportError) -> TLSIdentity {
        if let existing = try load() { return existing }
        try create(commonName: commonName)
        guard let created = try load() else { throw .tlsIdentityUnavailable(errSecItemNotFound) }
        return created
    }

    // MARK: Load

    private static func load() throws(TransportError) -> TLSIdentity? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity,
            kSecAttrApplicationTag: keyTag,
            kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecIdentityGetTypeID() else {
            throw .tlsIdentityUnavailable(status)
        }
        let identity = item as! SecIdentity // CF type checked above
        var certificate: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(identity, &certificate)
        guard certStatus == errSecSuccess, let certificate else { throw .tlsIdentityUnavailable(certStatus) }
        let der = SecCertificateCopyData(certificate) as Data
        return TLSIdentity(secIdentity: identity, certificateDER: der, fingerprint: Data(SHA256.hash(data: der)))
    }

    // MARK: Create

    private static func create(commonName: String) throws(TransportError) {
        // Clear half-created leftovers so the identity lookup cannot pair mismatched items.
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: keyTag] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: commonName] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: label] as CFDictionary)

        let keyAttributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
            kSecPrivateKeyAttrs: [
                kSecAttrIsPermanent: true,
                kSecAttrApplicationTag: keyTag,
                kSecAttrLabel: label,
            ] as [CFString: Any],
        ]
        var cfError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(keyAttributes as CFDictionary, &cfError),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let publicPKCS1 = SecKeyCopyExternalRepresentation(publicKey, &cfError) as Data?
        else {
            _ = cfError?.takeRetainedValue()
            throw .tlsIdentityUnavailable(errSecParam)
        }

        let der = try selfSignedCertificate(commonName: commonName, publicKeyPKCS1: publicPKCS1, signer: privateKey)
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw .tlsIdentityUnavailable(errSecDecode)
        }
        let status = SecItemAdd(
            [kSecClass: kSecClassCertificate, kSecValueRef: certificate, kSecAttrLabel: label] as CFDictionary, nil)
        guard status == errSecSuccess else { throw .tlsIdentityUnavailable(status) }
    }

    /// X.509 v3, sha256WithRSAEncryption, 20-year validity (the phone checks only the pin, and a
    /// long validity means the pin never has to change).
    private static func selfSignedCertificate(commonName: String, publicKeyPKCS1: Data, signer: SecKey)
        throws(TransportError) -> Data
    {
        let sha256WithRSA = DER.sequence(DER.oid([1, 2, 840, 113_549, 1, 1, 11]), DER.null)
        let rsaEncryption = DER.sequence(DER.oid([1, 2, 840, 113_549, 1, 1, 1]), DER.null)
        let name = DER.sequence(
            DER.set(DER.sequence(DER.oid([2, 5, 4, 10]), DER.utf8String("SmartConnectMac"))),
            DER.set(DER.sequence(DER.oid([2, 5, 4, 3]), DER.utf8String(commonName))))
        var serial = randomBytes(16)
        serial[0] &= 0x7F

        let tbs = DER.sequence(
            DER.explicit(0, DER.integer(2)), // v3
            DER.integer(serial),
            sha256WithRSA,
            name,
            DER.sequence(DER.utcTime("250101000000Z"), DER.utcTime("450101000000Z")),
            name,
            DER.sequence(rsaEncryption, DER.bitString(Array(publicKeyPKCS1))))

        var cfError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            signer, .rsaSignatureMessagePKCS1v15SHA256, Data(tbs) as CFData, &cfError) as Data?
        else {
            _ = cfError?.takeRetainedValue()
            throw .tlsIdentityUnavailable(errSecParam)
        }
        return Data(DER.sequence(tbs, sha256WithRSA, DER.bitString(Array(signature))))
    }
}

func randomBytes(_ count: Int) -> [UInt8] {
    var rng = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
}
