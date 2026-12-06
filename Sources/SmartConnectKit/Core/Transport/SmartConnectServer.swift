import Dispatch
import Foundation
import IOKit.ps
import Network
import os
import Security

// MARK: - Server events

public enum ServerEvent: Sendable {
    case listening(port: UInt16)
    case connected(PairedPhone, transport: ConnectionTransport)
    case disconnected(realDeviceId: String, reason: String)
    case error(String)
}

// MARK: - Control session (PhoneLink)

/// One verified WebSocket control session with a phone.
public actor ControlSession: PhoneLink {
    public nonisolated let linkID: UUID
    public nonisolated let phone: PairedPhone
    private let ws: WebSocketConnection
    private let identity: DeviceIdentity
    private let messageIDs: MessageIDGenerator

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        NetworkExecutor.queue.asUnownedSerialExecutor()
    }

    init(linkID: UUID = UUID(), phone: PairedPhone, ws: WebSocketConnection,
         identity: DeviceIdentity, messageIDs: MessageIDGenerator)
    {
        self.linkID = linkID
        self.phone = phone
        self.ws = ws
        self.identity = identity
        self.messageIDs = messageIDs
    }

    public func localAddress() async -> String? {
        await ws.localIPAddress
    }

    public func remoteAddress() async -> String? {
        await ws.remoteIPAddress
    }

    public func send<P: Encodable & Sendable>(_ service: ServiceID, _ payload: P) async throws(TransportError) {
        let envelope = OutgoingEnvelope(deviceId: identity.nonceId, service: service,
                                        msgId: messageIDs.next(), data: payload)
        let data: Data
        do {
            data = try envelope.encoded()
        } catch {
            throw .sendFailed("encode failed for \(service): \(error)")
        }
        try await ws.sendText(data)
    }

    func receive() async throws(TransportError) -> WebSocketMessage {
        try await ws.receive()
    }

    func ping() async throws(TransportError) {
        try await ws.ping()
    }

    func secondsSinceActivity() async -> Duration {
        await ws.secondsSinceActivity
    }

    func close() async {
        await ws.close()
    }

    func cancel() async {
        await ws.cancel()
    }
}

// MARK: - TLS WebSocket Server

/// Listens on TCP 52020 (TLS + WebSocket) for both control sessions (`/readyfor/`) and
/// discovery triggers (`/readyfor/mdns`), and advertises `_readyformdns._tcp` via Bonjour.
public actor SmartConnectServer {
    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "Server")

    public let identity: DeviceIdentity
    public let pairingStore: PairingStore
    public let multiplexer: ServiceMultiplexer
    public let port: UInt16
    private let messageIDs = MessageIDGenerator()

    private var currentToken: InviteToken
    private var listener: NWListener?
    private var activeSession: ControlSession?
    private var activeSessionTask: Task<Void, Never>?
    private var eventContinuations: [UUID: AsyncStream<ServerEvent>.Continuation] = [:]
    private var includeADBProxyProvider: (@Sendable () async -> Bool)?
    private var hotspotActiveProvider: (@Sendable () async -> Bool)?

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        NetworkExecutor.queue.asUnownedSerialExecutor()
    }

    public init(identity: DeviceIdentity, pairingStore: PairingStore, multiplexer: ServiceMultiplexer,
                port: UInt16 = PeerConstants.defaultControlPort)
    {
        self.identity = identity
        self.pairingStore = pairingStore
        self.multiplexer = multiplexer
        self.port = port
        currentToken = InviteToken.make()
    }

    /// Subscribes to server lifecycle events.
    public func events() -> AsyncStream<ServerEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
            eventContinuations[id] = continuation
        }
    }

    private func removeContinuation(_ id: UUID) {
        eventContinuations[id] = nil
    }

    private func emit(_ event: ServerEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    /// Configures optional callbacks to include USB ADB proxy policies and classify Direct Wi-Fi sessions.
    public func setTransportProviders(
        includeADBProxy: (@Sendable () async -> Bool)?,
        hotspotActive: (@Sendable () async -> Bool)?
    ) {
        self.includeADBProxyProvider = includeADBProxy
        self.hotspotActiveProvider = hotspotActive
    }

    /// Generates a fresh invite token (180 s TTL) and encodes the QR payload string.
    public func rotatePairingToken(includeADBProxy: Bool = false, ttl: Duration = .seconds(180))
        throws(ProtocolError) -> (InviteToken, String)
    {
        let token = InviteToken.make(ttl: ttl)
        currentToken = token
        let policies = NetworkInterfaces.policyAddresses(includeADBProxy: includeADBProxy).policiesArray()
        let qr = try PairingQRPayload(identity: identity, token: token, port: port, policies: policies).qrString()
        return (token, qr)
    }

    /// Returns the currently valid token (rotating if expired) for outbound discovery invites.
    public func validInviteToken() -> InviteToken {
        if currentToken.isExpired {
            currentToken = InviteToken.make()
        }
        return currentToken
    }

    public func activeLink() -> (any PhoneLink)? {
        activeSession
    }

    // MARK: Start / Stop

    public func start() throws(TransportError) {
        guard listener == nil else { return }

        let tlsOptions = NWProtocolTLS.Options()
        guard let secIdentity = sec_identity_create(identity.tls.secIdentity) else {
            throw .tlsIdentityUnavailable(errSecParam)
        }
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = 16 * 1024 * 1024

        let parameters = NWParameters(tls: tlsOptions, tcp: .init())
        parameters.allowLocalEndpointReuse = true
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw .listenerFailed("invalid port \(port)")
        }

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters, on: nwPort)
        } catch {
            throw .listenerFailed("\(error)")
        }

        let txt = Self.makeMDNSTXTRecord(identity: identity)
        newListener.service = NWListener.Service(name: identity.deviceName, type: "_readyformdns._tcp",
                                                 domain: "local.", txtRecord: txt)

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.assumeIsolated { isolated in
                switch state {
                case .ready:
                    let actualPort = isolated.listener?.port?.rawValue ?? isolated.port
                    isolated.emit(.listening(port: actualPort))
                case .failed(let error):
                    isolated.emit(.error("Listener failed: \(error)"))
                case .waiting(let error):
                    isolated.emit(.error("Listener waiting: \(error)"))
                default: break
                }
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.assumeIsolated { isolated in
                isolated.accept(connection)
            }
        }

        listener = newListener
        newListener.start(queue: NetworkExecutor.queue)
    }

    public func stop() {
        activeSessionTask?.cancel()
        activeSessionTask = nil
        if let session = activeSession {
            activeSession = nil
            Task { await session.close() }
        }
        listener?.cancel()
        listener = nil
    }

    /// Manually disconnects the currently connected phone without stopping the server listener.
    public func disconnectCurrentSession() async {
        guard let session = activeSession else { return }
        pairingStore.update(session.phone.realDeviceId) { $0.userDisconnected = true }
        activeSessionTask?.cancel()
        activeSessionTask = nil
        activeSession = nil
        await session.close()
    }

    private static func makeMDNSTXTRecord(identity: DeviceIdentity) -> NWTXTRecord {
        let timestamp = String(Int64(Date().timeIntervalSince1970))
        return NWTXTRecord([
            "deviceId": identity.nonceId,
            "deviceName": identity.deviceName,
            "type": "\(PeerConstants.typePC)",
            "os": "\(PeerConstants.osWindows)",
            "appType": "1",
            "cap": "0",
            "timestamp": timestamp,
            "fp": identity.tls.fingerprintHex,
        ])
    }

    // MARK: Connection handling

    private func accept(_ connection: NWConnection) {
        let ws = WebSocketConnection(connection: connection)
        Task {
            await ws.start()
            await self.handleIncoming(ws)
        }
    }

    private func handleIncoming(_ ws: WebSocketConnection) async {
        // Windows allows 40s from WebSocket upgrade to first frame.
        let firstMessage: WebSocketMessage
        do {
            firstMessage = try await receiveWithTimeout(.seconds(40), on: ws)
        } catch {
            await ws.cancel()
            return
        }

        switch firstMessage {
        case .binary(let frameData):
            await handleDiscoveryTrigger(frameData, on: ws)
        case .text(let jsonData):
            await handleControlSession(firstFrame: jsonData, on: ws)
        case .close:
            await ws.cancel()
        }
    }

    private func receiveWithTimeout(
        _ timeout: Duration,
        on ws: WebSocketConnection
    ) async throws(TransportError) -> WebSocketMessage {
        let timer = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled {
                await ws.cancel()
            }
        }
        defer { timer.cancel() }
        return try await ws.receive()
    }

    // MARK: /readyfor/mdns trigger

    private func handleDiscoveryTrigger(_ data: Data, on ws: WebSocketConnection) async {
        defer { Task { await ws.close() } }
        guard let frame = try? DiscoveryFrame(parsing: data), frame.kind == .sealed else {
            return
        }

        let matchedPhone = pairingStore.all.first { phone in
            DeviceIdentity.isNonce(frame.senderNonce, of: phone.realDeviceId)
        }
        guard let phone = matchedPhone else { return }

        let decrypted: Data?
        if let plain = try? frame.open(base64Key: phone.key) {
            decrypted = plain
        } else if let fallback = phone.phoneKey, let plain = try? frame.open(base64Key: fallback) {
            decrypted = plain
        } else {
            decrypted = nil
        }

        guard let decrypted,
              let trigger = try? JSONDecoder().decode(DiscoveryTrigger.self, from: decrypted),
              trigger.cmd == 0
        else { return }

        let token = validInviteToken()
        let includeADB = await (includeADBProxyProvider?() ?? false)
        let policyAddrs = NetworkInterfaces.policyAddresses(includeADBProxy: includeADB)
        guard !policyAddrs.isEmpty,
              let sealedInvite = try? DiscoveryInvite(identity: identity, token: token, port: port,
                                                      policies: policyAddrs.policiesArray())
                .sealed(by: identity, key: phone.key)
        else { return }

        try? await ws.sendBinary(sealedInvite)
        try? await Task.sleep(for: .seconds(1))
    }

    // MARK: Control session handshake & loop

    private func handleControlSession(firstFrame: Data, on ws: WebSocketConnection) async {
        guard let frame = try? InboundFrame(raw: firstFrame),
              frame.service == .manager,
              let hello = try? frame.decode(ManagerMessage.self),
              hello.cmd == ManagerMessage.Command.hello.rawValue
                || hello.cmd == ManagerMessage.Command.helloVariant.rawValue,
              let realId = hello.device?.realDeviceId, !realId.isEmpty
        else {
            await ws.cancel()
            return
        }

        // Accept with a valid invite token OR an already-paired realDeviceId.
        let isPaired = pairingStore.phone(realDeviceId: realId) != nil
        guard currentToken.accepts(hello.token) || isPaired else {
            await ws.cancel()
            return
        }

        var phone = pairingStore.recordForHello(realDeviceId: realId, deviceName: hello.device?.deviceName)
        if phone.userDisconnected {
            pairingStore.update(realId) { $0.userDisconnected = false }
            phone.userDisconnected = false
        }

        // Replace any stale active session cleanly.
        if let existing = activeSession {
            activeSessionTask?.cancel()
            await existing.close()
        }

        let session = ControlSession(phone: phone, ws: ws, identity: identity, messageIDs: messageIDs)
        activeSession = session

        do {
            let pcDevice = PCDeviceRecord(
                deviceId: identity.nonceId,
                realDeviceId: identity.realDeviceId,
                deviceName: identity.deviceName,
                sn: identity.serialNumber,
                skuUpper: identity.model,
                sku: identity.model,
                key: phone.key
            )
            try await session.send(.manager, VerifyReply(device: pcDevice))

            let status = DeviceStatusMessage(
                battery: Self.macBatteryPercent(),
                deviceName: identity.deviceName,
                realDeviceName: identity.deviceName,
                model: identity.model
            )
            try await session.send(.deviceStatus, status)
        } catch {
            activeSession = nil
            await session.cancel()
            emit(.error("Handshake reply failed: \(error)"))
            return
        }

        // Fallback EXCHANGE_KEY after 2s if the phone doesn't send cmd 1 first.
        let exchangeFallback = Task { [weak self, session, phone] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.sendExchangeKey(on: session, key: phone.key)
        }

        await multiplexer.linkDidVerify(session)
        let localIP = await session.localAddress()
        let remoteIP = await session.remoteAddress()
        let isHotspot = await (hotspotActiveProvider?() ?? false)
        let transport = NetworkInterfaces.classifyTransport(
            localIP: localIP,
            remoteIP: remoteIP,
            hotspotActive: isHotspot
        )
        emit(.connected(phone, transport: transport))

        let keepaliveTask = Task { [weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let session else { break }
                if await session.secondsSinceActivity() > .seconds(70) {
                    await session.cancel()
                    break
                }
                do {
                    try await session.ping()
                } catch {
                    break
                }
            }
        }

        var disconnectReason = "Connection closed"
        var exchangeSent = false

        while !Task.isCancelled {
            let message: WebSocketMessage
            do {
                message = try await session.receive()
            } catch {
                disconnectReason = "\(error)"
                break
            }

            switch message {
            case .text(let payload):
                guard let inbound = try? InboundFrame(raw: payload) else { continue }
                if inbound.service == .manager, let msg = try? inbound.decode(ManagerMessage.self) {
                    if msg.cmd == ManagerMessage.Command.secretKey.rawValue {
                        if let phoneKey = msg.device?.key, !phoneKey.isEmpty {
                            pairingStore.update(realId) { $0.phoneKey = phoneKey }
                        }
                        if !exchangeSent {
                            exchangeSent = true
                            exchangeFallback.cancel()
                            await sendExchangeKey(on: session, key: phone.key)
                        }
                    } else if msg.cmd == ManagerMessage.Command.disconnect.rawValue {
                        pairingStore.update(realId) { $0.userDisconnected = true }
                        disconnectReason = "Disconnected by phone"
                        break
                    }
                    continue
                }
                _ = await multiplexer.dispatch(inbound, on: session)
            case .binary:
                // Control channel uses UTF-8 JSON text frames only.
                continue
            case .close:
                disconnectReason = "Closed by phone"
                break
            }

            if disconnectReason == "Disconnected by phone" { break }
        }

        exchangeFallback.cancel()
        keepaliveTask.cancel()
        if activeSession?.linkID == session.linkID {
            activeSession = nil
        }
        await session.close()
        await multiplexer.linkDidClose(session)
        Self.logger.notice("Control session ended for \(realId, privacy: .public): \(disconnectReason, privacy: .public)")
        emit(.disconnected(realDeviceId: realId, reason: disconnectReason))
    }

    private func sendExchangeKey(on session: ControlSession, key: String) async {
        let payload = ExchangeKey(
            device: .init(
                deviceId: identity.realDeviceId,
                realDeviceId: identity.realDeviceId,
                deviceName: identity.deviceName,
                key: key,
                sn: identity.serialNumber
            )
        )
        try? await session.send(.manager, payload)
    }

    private static func macBatteryPercent() -> Int {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef]
        else { return 100 }
        for ps in list {
            if let desc = IOPSGetPowerSourceDescription(snapshot, ps)?.takeUnretainedValue() as? [String: Any],
               let cap = desc[kIOPSCurrentCapacityKey] as? Int
            {
                return cap
            }
        }
        return 100
    }
}
