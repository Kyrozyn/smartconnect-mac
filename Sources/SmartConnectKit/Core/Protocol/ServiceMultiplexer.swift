import Foundation

// MARK: - Link abstraction handed to features

/// The outbound half of a verified control connection, as seen by feature actors.
public protocol PhoneLink: Sendable {
    /// Stable id of this connection (for logging / identity comparisons).
    var linkID: UUID { get }
    /// The phone's stable identity (from the hello's `device.realDeviceId`).
    var phone: PairedPhone { get }
    /// The Mac's IP address the phone dialled. Used to offer only that address as an ICE
    /// candidate (docs/protocol/mirroring.md#pitfalls, item 4).
    func localAddress() async -> String?
    /// The phone's IP address on the control connection (used for LAN fex transfers).
    func remoteAddress() async -> String?
    /// Sends one envelope `{deviceId, srcServiceId, serviceId, msgId, data}` as a text frame.
    func send<P: Encodable & Sendable>(_ service: ServiceID, _ payload: P) async throws(TransportError)
}

extension PhoneLink {
    public func remoteAddress() async -> String? { nil }
}

// MARK: - Feature handler contract

/// A feature actor that owns one or more service ids.
public protocol ServiceHandler: AnyObject, Sendable {
    /// Service ids this handler receives.
    var services: Set<ServiceID> { get }
    /// Called for every inbound frame whose `serviceId` is in `services`, in arrival order.
    func handle(_ frame: InboundFrame, on link: any PhoneLink) async
    /// The phone passed the service 0 handshake on `link`.
    func linkDidVerify(_ link: any PhoneLink) async
    /// `link` closed (phone left, network loss, user disconnect).
    func linkDidClose(_ link: any PhoneLink) async
}

extension ServiceHandler {
    public func linkDidVerify(_ link: any PhoneLink) async {}
    public func linkDidClose(_ link: any PhoneLink) async {}
}

// MARK: - Multiplexer

/// Type-safe `serviceId` → feature router.
///
/// The control session awaits `dispatch` for each frame before reading the next one, so every
/// handler sees its frames in wire order even though the multiplexer itself is reentrant.
public actor ServiceMultiplexer {
    private var table: [ServiceID: any ServiceHandler] = [:]
    private var handlers: [any ServiceHandler] = []

    public init() {}

    public func register(_ handler: any ServiceHandler) {
        handlers.append(handler)
        for id in handler.services {
            precondition(table[id] == nil, "\(id) registered twice")
            table[id] = handler
        }
    }

    /// Routes one frame. Returns `false` when no feature owns the service (frame ignored, as the
    /// Windows app ignores unknown services).
    @discardableResult
    public func dispatch(_ frame: InboundFrame, on link: any PhoneLink) async -> Bool {
        guard let handler = table[frame.service] else { return false }
        await handler.handle(frame, on: link)
        return true
    }

    public func linkDidVerify(_ link: any PhoneLink) async {
        for h in handlers { await h.linkDidVerify(link) }
    }

    public func linkDidClose(_ link: any PhoneLink) async {
        for h in handlers { await h.linkDidClose(link) }
    }
}
