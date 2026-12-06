import Foundation

// Service 0 (manager) and service 25 (device status) payloads.
// Shapes: docs/protocol/pairing-and-discovery.md and device-status-and-tiles.md.

// MARK: - Phone → Mac

/// The phone's first frame on every control connection (`cmd` 0, or the `cmd` 3 variant),
/// and its `cmd 1` (sendSecretKey) / `cmd 6` (disconnect).
public struct ManagerMessage: Decodable, Sendable {
    public let ver: Int?
    public let cmd: Int
    public let token: String?
    public let paired: Int?
    public let ip: String?
    public let device: PhoneDeviceRecord?

    public enum Command: Int, Sendable {
        case hello = 0
        case secretKey = 1
        case deleteKey = 2
        case helloVariant = 3
        case disconnect = 6
    }
}

public struct PhoneDeviceRecord: Decodable, Sendable {
    public let deviceId: String?
    public let realDeviceId: String?
    public let deviceName: String?
    public let key: String?
    public let sn: String?
    public let verName: String?
}

// MARK: - Mac → phone

/// `device` object of the verify reply. `verName` and a stable non-empty `sn` are mandatory:
/// a null `verName` crashes the phone app, an empty `sn` poisons the PC row forever.
struct PCDeviceRecord: Encodable, Sendable {
    let deviceId: String
    let realDeviceId: String
    let deviceName: String
    let os = PeerConstants.osWindows
    let type = PeerConstants.typePC
    let scType = PeerConstants.scType
    let verCode = PeerConstants.verCode
    let verName = PeerConstants.verName
    let appVer = PeerConstants.verName
    let minVerCode = PeerConstants.minVerCode
    let sn: String
    let skuUpper: String
    let sku: String
    let cap = 0
    let caps = PeerConstants.deviceCaps
    let serviceVersions = PeerConstants.serviceVersions
    let key: String
    let isPaired = true

    enum CodingKeys: String, CodingKey {
        case deviceId, realDeviceId, deviceName, os, type, scType, verCode, verName, appVer
        case minVerCode, sn, skuUpper = "Sku", sku, cap, caps, serviceVersions, key, isPaired
    }
}

/// Service 0 `cmd 0` TOKEN_VALIDATION. The phone accepts the link when `cmd == 0`,
/// `token == "OK"` and `device.realDeviceId` is non-empty.
struct VerifyReply: Encodable, Sendable {
    let ver = 3
    let cmd = 0
    let token = "OK"
    let paired = 1
    let connType = 1
    let device: PCDeviceRecord
    let serviceVersions = PeerConstants.serviceVersions
}

/// Service 0 `cmd 1` EXCHANGE_KEY — the pairing commit. `device.deviceId` MUST be the PC's
/// `realDeviceId` (not the nonce id) or the phone's tile never shows "connected".
struct ExchangeKey: Encodable, Sendable {
    struct Device: Encodable, Sendable {
        let deviceId: String
        let realDeviceId: String
        let deviceName: String
        let key: String
        let sn: String
        let cap = 0
        let os = PeerConstants.osWindows
        let type = PeerConstants.typePC
        let i3 = 1
        let verCode = PeerConstants.verCode
        let verName = PeerConstants.verName
    }

    let ver = 3
    let cmd = 1
    let paired = 1
    let device: Device
}

/// Service 25 `cmd 1`: PC status + the tile capability map. Each message replaces the phone's
/// whole map, so it is always sent complete.
struct DeviceStatusMessage: Encodable, Sendable {
    let ver = "1"
    let cmd = 1
    let cap = PeerConstants.tileCaps
    let battery: Int
    let deviceName: String
    let realDeviceName: String
    let model: String
}
