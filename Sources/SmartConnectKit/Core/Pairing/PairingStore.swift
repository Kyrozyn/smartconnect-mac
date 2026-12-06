import Foundation
import Security
import Synchronization

/// One paired phone. `key` (the per-pair key we generated) seals discovery frames both ways.
public struct PairedPhone: Codable, Sendable, Hashable, Identifiable {
    public var id: String { realDeviceId }
    public let realDeviceId: String
    public var deviceName: String
    /// base64 of 32 random bytes; the AES-256-GCM key for discovery frames.
    public var key: String
    /// The phone's own key from its `cmd 1`; fallback when decrypting its frames.
    public var phoneKey: String?
    /// Last `/readyfor/mdns` endpoint the phone advertised (for Wi-Fi dial-back).
    public var lastMdnsHost: String?
    public var lastMdnsPort: UInt16?
    /// Set when the user tapped Disconnect on the phone (svc 0 `cmd 6`): no auto-reconnect.
    public var userDisconnected: Bool = false
}

/// Keychain-backed store of paired phones (per-pair keys are secrets, so not UserDefaults).
public final class PairingStore: Sendable {
    private static let service = "com.smartconnectmac.pairings"
    private let records: Mutex<[String: PairedPhone]>

    public init() {
        records = Mutex(Self.read())
    }

    public var all: [PairedPhone] { records.withLock { Array($0.values) } }

    public func phone(realDeviceId: String) -> PairedPhone? {
        records.withLock { $0[realDeviceId] }
    }

    /// Returns the stored record or creates one with a fresh per-pair key.
    public func recordForHello(realDeviceId: String, deviceName: String?) -> PairedPhone {
        let updated = records.withLock { map -> [String: PairedPhone] in
            var phone = map[realDeviceId]
                ?? PairedPhone(realDeviceId: realDeviceId, deviceName: deviceName ?? "Phone",
                               key: Data(randomBytes(32)).base64EncodedString())
            if let deviceName, !deviceName.isEmpty { phone.deviceName = deviceName }
            map[realDeviceId] = phone
            return map
        }
        Self.write(updated)
        return updated[realDeviceId]!
    }

    public func update(_ realDeviceId: String, _ mutate: (inout PairedPhone) -> Void) {
        let snapshot = records.withLock { map -> [String: PairedPhone]? in
            guard var phone = map[realDeviceId] else { return nil }
            mutate(&phone)
            map[realDeviceId] = phone
            return map
        }
        if let snapshot { Self.write(snapshot) }
    }

    public func remove(_ realDeviceId: String) {
        let snapshot = records.withLock { map in
            map[realDeviceId] = nil
            return map
        }
        Self.write(snapshot)
    }

    // MARK: Keychain

    private static func read() -> [String: PairedPhone] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: "records",
            kSecReturnData: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let decoded = try? JSONDecoder().decode([String: PairedPhone].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func write(_ map: [String: PairedPhone]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        let match: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "records",
        ]
        let status = SecItemUpdate(match as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = match
            add[kSecValueData] = data
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

/// Invite token: 32 random bytes → base64 with `=`, `+`, `/` replaced by random alphanumerics.
/// Not single-use; valid for its whole TTL; compared in constant time.
public struct InviteToken: Sendable, Equatable {
    public let value: String
    public let expires: ContinuousClock.Instant

    public static func make(ttl: Duration = .seconds(180)) -> InviteToken {
        let alnum = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var rng = SystemRandomNumberGenerator()
        let value = String(Data(randomBytes(32)).base64EncodedString().map { c in
            "=+/".contains(c) ? alnum.randomElement(using: &rng)! : c
        })
        return InviteToken(value: value, expires: .now + ttl)
    }

    public var isExpired: Bool { ContinuousClock.now >= expires }

    public func accepts(_ candidate: String?) -> Bool {
        guard let candidate, !isExpired else { return false }
        let a = Array(value.utf8), b = Array(candidate.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
