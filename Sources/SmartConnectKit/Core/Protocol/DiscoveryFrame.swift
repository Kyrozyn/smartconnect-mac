import CryptoKit
import Foundation

/// Sealed discovery frame used on `/readyfor/mdns` (one binary WebSocket frame) and on the BLE
/// characteristic `0x0722`:
///
/// ```
/// offset size  field
/// 0      16    sender's nonce id (raw)
/// 16     1     type: 1 sealed, 2 plaintext, 3 "cannot decrypt"
/// 17     12    IV
/// 29     n+16  AES-256-GCM ciphertext ‖ tag;  AAD = bytes 0..<17
/// ```
///
/// Types 2 and 3 make the receiver *unpair* the sender, so we only ever emit type 1.
/// Parsing uses zero-copy `Data` slices (Span/RawSpan accessors on Data require macOS 26).
public struct DiscoveryFrame: Sendable {
    public enum Kind: UInt8, Sendable { case sealed = 1, plaintext = 2, cannotDecrypt = 3 }

    public let senderNonce: Data
    public let kind: Kind
    public let iv: Data
    public let ciphertextAndTag: Data
    private let aad: Data

    static let headerLength = 16 + 1 + 12
    static let tagLength = 16

    public init(parsing frame: Data) throws(ProtocolError) {
        guard frame.count >= Self.headerLength + Self.tagLength else {
            throw .discoveryFrameTooShort(frame.count)
        }
        let base = frame.startIndex
        guard let kind = Kind(rawValue: frame[base + 16]) else {
            throw .discoveryUnsupportedType(frame[base + 16])
        }
        self.kind = kind
        senderNonce = frame[base..<base + 16]
        aad = frame[base..<base + 17]
        iv = frame[base + 17..<base + 29]
        ciphertextAndTag = frame[(base + 29)...]
    }

    /// Decrypts a type-1 frame with a base64 per-pair key.
    public func open(base64Key: String) throws(ProtocolError) -> Data {
        guard kind == .sealed, let keyData = Data(base64Encoded: base64Key), keyData.count == 32 else {
            throw .discoveryDecryptionFailed
        }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: iv),
                ciphertext: ciphertextAndTag.dropLast(Self.tagLength),
                tag: ciphertextAndTag.suffix(Self.tagLength))
            return try AES.GCM.open(box, using: SymmetricKey(data: keyData), authenticating: aad)
        } catch {
            throw .discoveryDecryptionFailed
        }
    }

    /// Builds a type-1 frame: prefix is the **sender's** (our) nonce id.
    public static func seal(_ plaintext: Data, senderNonce: Data, base64Key: String,
                            iv: Data? = nil) throws(ProtocolError) -> Data
    {
        guard senderNonce.count == 16, let keyData = Data(base64Encoded: base64Key), keyData.count == 32 else {
            throw .encodingFailed("bad nonce or key")
        }
        var header = senderNonce
        header.append(Kind.sealed.rawValue)
        do {
            let nonce = try AES.GCM.Nonce(data: iv ?? Data(randomBytes(12)))
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: keyData), nonce: nonce,
                                       authenticating: header)
            return header + Data(nonce) + box.ciphertext + box.tag
        } catch {
            throw .encodingFailed(String(describing: error))
        }
    }
}

/// Sealed payload `cmd 1` (invite: "dial me here"). The phone requires non-empty `token`, `fp`,
/// `policies` and `wsPort > 0`; a PC-initiated invite leaves out `reqId`.
public struct DiscoveryInvite: Encodable, Sendable {
    let ver = 2
    let cmd = 1
    let deviceId: String
    let deviceName: String
    let fp: String
    let token: String
    let policies: [[String: [String]]]
    let wsPort: UInt16
    let appVer = PeerConstants.verName
    let verCode = PeerConstants.verCode
    let os = PeerConstants.osWindows
    let scType = PeerConstants.scType
    let type = PeerConstants.typePC

    public init(identity: DeviceIdentity, token: InviteToken, port: UInt16, lanAddresses: [String]) {
        self.init(identity: identity, token: token, port: port, policies: [["wifi": lanAddresses]])
    }

    public init(identity: DeviceIdentity, token: InviteToken, port: UInt16, policies: [[String: [String]]]) {
        deviceId = identity.nonceId
        deviceName = identity.deviceName
        fp = identity.tls.fingerprintBase64
        self.token = token.value
        self.policies = policies
        wsPort = port
    }

    public func sealed(by identity: DeviceIdentity, key: String) throws(ProtocolError) -> Data {
        let json: Data
        do { json = try JSONEncoder().encode(self) } catch { throw .encodingFailed(String(describing: error)) }
        return try DiscoveryFrame.seal(json, senderNonce: identity.nonceBytes, base64Key: key)
    }
}

/// Sealed payload `cmd 0` (trigger: "send me an invite"), sent by the phone's Connect button.
public struct DiscoveryTrigger: Decodable, Sendable {
    public let ver: Int?
    public let cmd: Int
    public let serviceId: Int?
    public let reqId: Int?
    public let deviceId: String?
}
