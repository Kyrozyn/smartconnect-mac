import Dispatch
import Foundation
import Network
import Security

/// Discovers paired phones advertising `_readyformdns._tcp` on the LAN and pushes sealed
/// `cmd 1` invites to `/readyfor/mdns` when the phone is in the foreground.
public actor MDNSDiscoveryService {
    public struct DiscoveredPhone: Sendable {
        public let realDeviceId: String
        public let endpoint: NWEndpoint
        public let host: String?
        public let port: UInt16?
    }

    private let identity: DeviceIdentity
    private let pairingStore: PairingStore
    private var browser: NWBrowser?
    private var discovered: [String: DiscoveredPhone] = [:]

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        NetworkExecutor.queue.asUnownedSerialExecutor()
    }

    public init(identity: DeviceIdentity, pairingStore: PairingStore) {
        self.identity = identity
        self.pairingStore = pairingStore
    }

    public func start() {
        guard browser == nil else { return }
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_readyformdns._tcp", domain: "local.")
        let params = NWParameters.tcp
        let newBrowser = NWBrowser(for: descriptor, using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            self.assumeIsolated { isolated in
                isolated.processBrowseResults(results)
            }
        }
        browser = newBrowser
        newBrowser.start(queue: NetworkExecutor.queue)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        discovered.removeAll()
    }

    public func endpoint(for realDeviceId: String) -> DiscoveredPhone? {
        discovered[realDeviceId]
    }

    /// Pushes a sealed `cmd 1` invite to the phone's `/readyfor/mdns` WebSocket endpoint.
    /// The phone then dials back to our control port (52020) within ~0.2 s.
    public func sendInvite(to phone: PairedPhone, host: String, port: UInt16,
                           token: InviteToken, controlPort: UInt16,
                           includeADBProxy: Bool = false) async throws(TransportError)
    {
        let policyAddrs = NetworkInterfaces.policyAddresses(includeADBProxy: includeADBProxy)
        guard !policyAddrs.isEmpty else {
            throw .connectionFailed("no active LAN or USB interface")
        }

        let sealedFrame: Data
        do {
            sealedFrame = try DiscoveryInvite(identity: identity, token: token, port: controlPort,
                                              policies: policyAddrs.policiesArray()).sealed(by: identity, key: phone.key)
        } catch {
            throw .sendFailed("invite seal failed: \(error)")
        }

        let formattedHost = host.contains(":") ? "[\(host)]" : host
        guard let url = URL(string: "wss://\(formattedHost):\(port)/readyfor/mdns") else {
            throw .connectionFailed("invalid /readyfor/mdns URL for \(host):\(port)")
        }

        let tlsOptions = NWProtocolTLS.Options()
        // Phone presents its own self-signed cert; the invite itself is AES-256-GCM sealed.
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, complete in complete(true) },
            NetworkExecutor.queue
        )

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true

        let params = NWParameters(tls: tlsOptions, tcp: .init())
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let conn = NWConnection(to: .url(url), using: params)
        let ws = WebSocketConnection(connection: conn)
        do {
            try await ws.waitUntilReady(timeout: .seconds(5))
            try await ws.sendBinary(sealedFrame)
            // Keep socket open briefly (docs/protocol/pairing-and-discovery.md suggests ~5 s linger).
            try? await Task.sleep(for: .seconds(5))
            await ws.close()
        } catch {
            await ws.cancel()
            throw error
        }
    }

    // MARK: Browse processing

    private func processBrowseResults(_ results: Set<NWBrowser.Result>) {
        let paired = pairingStore.all
        guard !paired.isEmpty else { return }

        for result in results {
            guard case .bonjour(let txt) = result.metadata,
                  let deviceIdB64 = txt["deviceId"],
                  let nonceData = Data(base64Encoded: deviceIdB64),
                  let match = paired.first(where: { DeviceIdentity.isNonce(nonceData, of: $0.realDeviceId) })
            else { continue }

            let existing = discovered[match.realDeviceId]
            if existing?.endpoint == result.endpoint { continue }

            discovered[match.realDeviceId] = DiscoveredPhone(
                realDeviceId: match.realDeviceId, endpoint: result.endpoint, host: nil, port: nil)
            resolveServiceEndpoint(result.endpoint, for: match.realDeviceId)
        }
    }

    private func resolveServiceEndpoint(_ endpoint: NWEndpoint, for realDeviceId: String) {
        let probe = NWConnection(to: endpoint, using: .tcp)
        probe.stateUpdateHandler = { [weak self, weak probe] state in
            guard let self, let probe else { return }
            switch state {
            case .ready:
                let remote = probe.currentPath?.remoteEndpoint
                probe.cancel()
                if case .hostPort(let host, let port)? = remote {
                    let hostStr = "\(host)".components(separatedBy: "%").first ?? "\(host)"
                    let portVal = port.rawValue
                    self.assumeIsolated { isolated in
                        isolated.discovered[realDeviceId] = DiscoveredPhone(
                            realDeviceId: realDeviceId, endpoint: endpoint, host: hostStr, port: portVal)
                        isolated.pairingStore.update(realDeviceId) {
                            $0.lastMdnsHost = hostStr
                            $0.lastMdnsPort = portVal
                        }
                    }
                }
            case .failed, .cancelled:
                probe.cancel()
            default: break
            }
        }
        probe.start(queue: NetworkExecutor.queue)
    }
}
