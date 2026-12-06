import Foundation
import Synchronization

// MARK: - Errors (typed throws)

/// Errors raised while decoding/encoding Smart Connect control-channel and discovery messages.
public enum ProtocolError: Error, Sendable, Equatable {
    case malformedEnvelope(String)
    case malformedPayload(service: Int, String)
    case encodingFailed(String)
    case unexpectedFirstFrame
    case authenticationRejected
    case discoveryFrameTooShort(Int)
    case discoveryUnsupportedType(UInt8)
    case discoveryDecryptionFailed
    case discoveryUnknownSender
}

/// Errors raised by the TLS/WebSocket transport.
public enum TransportError: Error, Sendable, Equatable {
    case tlsIdentityUnavailable(OSStatus)
    case listenerFailed(String)
    case connectionFailed(String)
    case sendFailed(String)
    case receiveFailed(String)
    case closed
    case timedOut
    case notConnected
}

// MARK: - Service IDs

/// `serviceId` / `srcServiceId` values used on the control channel (docs/protocol/README.md#service-ids).
public struct ServiceID: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByIntegerLiteral,
    CustomStringConvertible
{
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public init(integerLiteral value: Int) { self.rawValue = value }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(Int.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    public var description: String { "svc \(rawValue)" }

    /// Handshake, pairing commit (EXCHANGE_KEY), disconnect.
    public static let manager: ServiceID = 0
    /// View-level session control for mirror / desktop / virtual phone.
    public static let viewSession: ServiceID = 1
    /// Notifications of apps on the phone's "show list".
    public static let notifications: ServiceID = 5
    /// Text clipboard both ways (`data.msgId` selects the message type).
    public static let clipboard: ServiceID = 9
    /// App Stream: WebRTC signalling for the mirror and per-app windows.
    public static let appStream: ServiceID = 15
    /// Input, PC → phone.
    public static let input: ServiceID = 16
    /// Launchable app list.
    public static let appList: ServiceID = 17
    /// Pairing helper: QR `wsData.serviceId`, source of tile-initiated requests.
    public static let devicePaired: ServiceID = 19
    /// Device status and feature-tile capability map.
    public static let deviceStatus: ServiceID = 25
    /// Notifications of apps not on the show list (mostly removals).
    public static let notificationsOther: ServiceID = 37
    /// File Station: NFSv3 handshake (`cmd=1001`) and status checks (`cmd=2006/2007`).
    public static let fileStation: ServiceID = 168
}

// MARK: - Peer constants (what we claim to be)

/// Values the phone gates on. The PC must look like the Windows app build 09.0.3.013.000
/// (`os` 6, `type` 4, `verCode >= 700000000`). See docs/protocol/README.md#versioning-gates.
public enum PeerConstants {
    public static let qrPrefix = "motorolardpconnection"
    public static let qrVersion = "3.0.0"
    public static let verCode: Int64 = 903_013_000
    public static let verName = "09.0.3.013.000"
    public static let osWindows = 6
    public static let typePC = 4
    public static let scType = 2
    public static let defaultControlPort: UInt16 = 52020
    public static let minVerCode: [String: Int64] = ["1": 7_000_000, "2": 700_000_000, "3": 7_000_000, "4": 7_000_000]

    /// Only services with a working Mac-side handler are advertised: a tile with nothing behind it
    /// times out on the phone. Versions are the Windows 09.0.3.013 values.
    /// `"9" >= 2` is the clipboard gate; never send `rfaServiceVersions`.
    public static let serviceVersions: [String: Int] = ["0": 3, "1": 10, "5": 2, "9": 4, "15": 16, "25": 1]

    /// `device.caps`, copied from Windows for the implemented services.
    public static let deviceCaps: [String: Int] = ["1": 2, "5": 2, "9": 3, "15": 3, "16": 3]

    /// Service 25 `cap` map. A tile appears only if its service is in BOTH `serviceVersions` and
    /// this map. Bit 1 = available; never set 8 (in use) or 16 (turned off).
    /// "1" = Screen share / Mobile desktop tiles, "15" = App streaming tile.
    public static let tileCaps: [String: Int] = ["1": 1, "15": 1]
}

// MARK: - Inbound envelope

/// The envelope fields every control-channel message carries. Decoded first, cheaply, so the
/// router can dispatch on `serviceId`; the feature then decodes its own typed payload from the
/// same bytes (`InboundFrame.decode`).
public struct EnvelopeHeader: Decodable, Sendable {
    /// Sender's *nonce* id. Never key state on it — use the hello's `device.realDeviceId`.
    public let deviceId: String?
    public let srcServiceId: ServiceID?
    public let serviceId: ServiceID
    /// 64-bit per-sender counter (the phone wraps at 2147483647).
    public let msgId: Int64?
}

/// A fully typed inbound envelope.
public struct Envelope<Payload: Decodable & Sendable>: Decodable, Sendable {
    public let deviceId: String?
    public let srcServiceId: ServiceID?
    public let serviceId: ServiceID
    public let msgId: Int64?
    public let data: Payload
}

/// One UTF-8 JSON text frame received from the phone, with its pre-decoded header.
public struct InboundFrame: Sendable {
    public let header: EnvelopeHeader
    public let raw: Data

    public init(raw: Data) throws(ProtocolError) {
        self.raw = raw
        do {
            header = try JSONDecoder().decode(EnvelopeHeader.self, from: raw)
        } catch {
            throw .malformedEnvelope(String(describing: error))
        }
    }

    public var service: ServiceID { header.serviceId }

    /// Decodes the `data` object as `P`. Types must match exactly (the phone uses Gson, and so
    /// must we): booleans are booleans, 64-bit ids are `Int64`, nested JSON strings are `String`.
    public func decode<P: Decodable & Sendable>(_: P.Type = P.self) throws(ProtocolError) -> P {
        do {
            return try JSONDecoder().decode(Envelope<P>.self, from: raw).data
        } catch {
            throw .malformedPayload(service: header.serviceId.rawValue, String(describing: error))
        }
    }

    /// Most services carry `{cmd: Int, ...}`; this reads just the command selector.
    public func command() -> Int? {
        (try? decode(CommandProbe.self))?.cmd
    }
}

private struct CommandProbe: Decodable, Sendable { let cmd: Int? }

// MARK: - Outbound envelope

/// `{"deviceId", "srcServiceId", "serviceId", "msgId", "data"}` as both apps send it.
public struct OutgoingEnvelope<Payload: Encodable & Sendable>: Encodable, Sendable {
    public let deviceId: String
    public let srcServiceId: ServiceID
    public let serviceId: ServiceID
    public let msgId: Int64
    public let data: Payload

    public init(deviceId: String, service: ServiceID, msgId: Int64, data: Payload) {
        self.deviceId = deviceId
        self.srcServiceId = service
        self.serviceId = service
        self.msgId = msgId
        self.data = data
    }

    public func encoded() throws(ProtocolError) -> Data {
        do {
            return try OutgoingEnvelope.encoder.encode(self)
        } catch {
            throw .encodingFailed(String(describing: error))
        }
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }
}

// MARK: - Loose JSON (only where the wire genuinely varies in type)

/// A JSON value that keeps integers as `Int64` (some ids exceed 2^53) and never coerces
/// numbers into booleans.
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

// MARK: - Shared message-id counter

/// Per-sender `msgId` counter shared by every outgoing message of this PC.
/// The phone counts modulo 2147483647; we do the same so ids stay a Java `int`.
public final class MessageIDGenerator: Sendable {
    private let counter = Mutex<Int64>(0)
    public init() {}

    public func next() -> Int64 {
        counter.withLock { value in
            value = value >= 2_147_483_646 ? 1 : value + 1
            return value
        }
    }
}
