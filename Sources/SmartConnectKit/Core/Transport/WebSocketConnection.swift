import Dispatch
import Foundation
import Network
import Synchronization

/// The single serial queue every Network.framework object of the server runs on.
///
/// Network.framework on macOS 15 still requires a `DispatchQueue` for `start(queue:)`. Instead of
/// hopping between that queue and Swift concurrency with `DispatchQueue.async`, the queue *is* the
/// serial executor of the transport actors (`SmartConnectServer`, `WebSocketConnection`,
/// `ControlSession`), so NW callbacks enter actor isolation synchronously via `assumeIsolated`.
/// (On macOS 26 the structured-concurrency `NetworkListener`/`NetworkConnection` API can replace
/// this bridge entirely.)
public enum NetworkExecutor {
    public static let queue = DispatchSerialQueue(label: "SmartConnect.network", qos: .userInitiated)
}

/// One WebSocket message as the control channel sees it.
public enum WebSocketMessage: Sendable {
    case text(Data)
    case binary(Data)
    case close
}

/// Async/await wrapper around one TLS + WebSocket `NWConnection`.
public actor WebSocketConnection {
    public nonisolated let connection: NWConnection
    private var closed = false
    private var lastActivity = ContinuousClock.now

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        NetworkExecutor.queue.asUnownedSerialExecutor()
    }

    public init(connection: NWConnection) {
        self.connection = connection
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.assumeIsolated { isolatedSelf in
                switch state {
                case .failed, .cancelled: isolatedSelf.closed = true
                default: break
                }
            }
        }
        connection.start(queue: NetworkExecutor.queue)
    }

    /// Waits for the connection to reach `.ready` (used for outbound dials).
    public func waitUntilReady(timeout: Duration = .seconds(10)) async throws(TransportError) {
        let result: Result<Void, TransportError> = await withCheckedContinuation { continuation in
            let once = OnceFlag()
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: .success(())) }
                case .failed(let error), .waiting(let error):
                    if once.claim() { continuation.resume(returning: .failure(.connectionFailed("\(error)"))) }
                case .cancelled:
                    self?.assumeIsolated { $0.closed = true }
                    if once.claim() { continuation.resume(returning: .failure(.closed)) }
                default: break
                }
            }
            connection.start(queue: NetworkExecutor.queue)
            Task {
                try? await Task.sleep(for: timeout)
                if once.claim() { continuation.resume(returning: .failure(.timedOut)) }
            }
        }
        try result.get()
    }

    public var secondsSinceActivity: Duration { ContinuousClock.now - lastActivity }

    public var localIPAddress: String? {
        Self.extractIP(from: connection.currentPath?.localEndpoint)
    }

    public var remoteIPAddress: String? {
        Self.extractIP(from: connection.currentPath?.remoteEndpoint)
    }

    private static func extractIP(from endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        let raw: String
        switch host {
        case .ipv4(let v4): raw = "\(v4)"
        case .ipv6(let v6): raw = "\(v6)"
        case .name(let name, _): raw = name
        @unknown default: return nil
        }
        let withoutZone = raw.components(separatedBy: "%").first ?? raw
        if withoutZone.lowercased().hasPrefix("::ffff:") {
            return String(withoutZone.dropFirst("::ffff:".count))
        }
        return withoutZone
    }

    // MARK: Receive

    private enum ReceiveStep {
        case message(WebSocketMessage)
        case controlFrame
    }

    public func receive() async throws(TransportError) -> WebSocketMessage {
        while !closed {
            let result: Result<ReceiveStep, TransportError> = await withCheckedContinuation { continuation in
                connection.receiveMessage { content, context, _, error in
                    if let error {
                        continuation.resume(returning: .failure(.receiveFailed("\(error)")))
                        return
                    }
                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata
                    switch metadata?.opcode {
                    case .text: continuation.resume(returning: .success(.message(.text(content ?? Data()))))
                    case .binary: continuation.resume(returning: .success(.message(.binary(content ?? Data()))))
                    case .close: continuation.resume(returning: .success(.message(.close)))
                    case .ping, .pong: continuation.resume(returning: .success(.controlFrame))
                    default:
                        // EOF without a message (peer dropped TCP).
                        continuation.resume(
                            returning: content == nil ? .failure(.closed) : .success(.message(.binary(content!)))
                        )
                    }
                }
            }
            lastActivity = .now
            switch try result.get() {
            case .message(let msg): return msg
            case .controlFrame: continue
            }
        }
        throw .closed
    }

    // MARK: Send

    public func sendText(_ data: Data) async throws(TransportError) {
        try await send(data, opcode: .text)
    }

    public func sendBinary(_ data: Data) async throws(TransportError) {
        try await send(data, opcode: .binary)
    }

    /// WebSocket ping; the pong (answered by the phone's library) counts as activity.
    public func ping() async throws(TransportError) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        metadata.setPongHandler(NetworkExecutor.queue) { [weak self] error in
            guard error == nil, let self else { return }
            self.assumeIsolated { $0.lastActivity = .now }
        }
        try await send(Data(), metadata: metadata)
    }

    private func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode) async throws(TransportError) {
        try await send(data, metadata: NWProtocolWebSocket.Metadata(opcode: opcode))
    }

    private func send(_ data: Data, metadata: NWProtocolWebSocket.Metadata) async throws(TransportError) {
        guard !closed else { throw .closed }
        let context = NWConnection.ContentContext(identifier: "ws", metadata: [metadata])
        let result: Result<Void, TransportError> = await withCheckedContinuation { continuation in
            connection.send(content: data, contentContext: context, isComplete: true,
                            completion: .contentProcessed { error in
                                continuation.resume(returning: error.map { .failure(.sendFailed("\($0)")) } ?? .success(()))
                            })
        }
        try result.get()
    }

    // MARK: Close

    public func close() async {
        guard !closed else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .protocolCode(.normalClosure)
        try? await send(Data(), metadata: metadata)
        cancel()
    }

    /// Drops the TCP connection without a close frame (what Windows does on a bad token).
    public func cancel() {
        closed = true
        connection.cancel()
    }
}

/// One-shot latch for continuation races (ready vs. timeout).
final class OnceFlag: Sendable {
    private let flag = Mutex(false)
    func claim() -> Bool {
        flag.withLock { taken in
            defer { taken = true }
            return !taken
        }
    }
}
