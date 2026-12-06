import CryptoKit
import Foundation
import SystemConfiguration

/// This Mac's Smart Connect identity (docs/protocol/pairing-and-discovery.md#identity-and-trust).
public struct DeviceIdentity: Sendable {
    /// Stable id: base64 of 16 random bytes. The phone keys its pairing record on it.
    public let realDeviceId: String
    /// Rotating id for envelopes, mDNS TXT and discovery prefixes. New per launch.
    public let nonceId: String
    public let deviceName: String
    /// Machine model shown as `sku` / `model` (e.g. `Mac15,3`).
    public let model: String
    public let tls: TLSIdentity

    /// `sn`: stable, non-empty, UUID-shaped, derived from `realDeviceId` (same rule as the
    /// reference implementation). An empty `sn` permanently breaks pairing on the phone.
    public var serialNumber: String {
        let h = SHA256.hash(data: Data(realDeviceId.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let c = Array(h)
        return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20...]))"
    }

    /// Raw 16 bytes of `nonceId` (discovery frame prefix).
    public var nonceBytes: Data { Data(base64Encoded: nonceId) ?? Data() }

    public static func loadOrCreate(defaults: UserDefaults = .standard) throws(TransportError) -> DeviceIdentity {
        let key = "identity.realDeviceId"
        let realId: String
        if let stored = defaults.string(forKey: key), Data(base64Encoded: stored)?.count == 16 {
            realId = stored
        } else {
            realId = Data(randomBytes(16)).base64EncodedString()
            defaults.set(realId, forKey: key)
        }
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        let tls = try TLSIdentityStore.loadOrCreate(commonName: name)
        return DeviceIdentity(
            realDeviceId: realId, nonceId: Self.makeNonce(realDeviceId: realId), deviceName: name,
            model: Self.hardwareModel(), tls: tls)
    }

    // MARK: Nonce ids

    /// `salt(8) ‖ SHA-256(realDeviceIdBytes ‖ salt)[0..<8]`, base64.
    public static func makeNonce(realDeviceId: String, salt: [UInt8]? = nil) -> String {
        let actualSalt = salt ?? randomBytes(8)
        return Data(salted(realDeviceId: realDeviceId, salt: actualSalt)).base64EncodedString()
    }

    /// Whether a 16-byte nonce id was derived from `realDeviceId`.
    public static func isNonce(_ nonce: Data, of realDeviceId: String) -> Bool {
        guard nonce.count == 16 else { return false }
        return salted(realDeviceId: realDeviceId, salt: Array(nonce.prefix(8))) == Array(nonce)
    }

    private static func salted(realDeviceId: String, salt: [UInt8]) -> [UInt8] {
        let real = Data(base64Encoded: realDeviceId) ?? Data(realDeviceId.utf8)
        var hasher = SHA256()
        hasher.update(data: real)
        hasher.update(data: salt)
        return salt + Array(hasher.finalize().prefix(8))
    }

    private static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
