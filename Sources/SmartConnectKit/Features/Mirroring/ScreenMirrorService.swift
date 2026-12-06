import Foundation
import os

// MARK: - Public models & events

public struct PhoneApp: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(userId):\(pkg):\(cmp ?? "")" }
    public let pkg: String
    public let name: String
    public let userId: Int
    public let cmp: String?
    public let iconName: String?

    public init(pkg: String, name: String, userId: Int = 0, cmp: String? = nil, iconName: String? = nil) {
        self.pkg = pkg
        self.name = name
        self.userId = userId
        self.cmp = cmp
        self.iconName = iconName
    }
}

public struct MirrorSessionSnapshot: Sendable, Hashable, Identifiable {
    public var id: Int64 { sessionId }
    public let sessionId: Int64
    public var packageName: String
    public var title: String
    public var displayId: Int64?
    public var width: Int
    public var height: Int
}

public enum MirrorViewMode: Int, Sendable {
    /// Mirrors the phone's main display (`pkg: "mirror"`).
    case mirror = 1
    /// Motorola Mobile Desktop (`pkg: "desktop"`).
    case desktop = 2
    /// Virtual Phone on a separate virtual display (`pkg: "mobile"`), keeping the physical screen off.
    case virtualPhone = 3
}

public enum MirrorEvent: Sendable {
    case sessionStarted(MirrorSessionSnapshot)
    case sessionUpdated(MirrorSessionSnapshot)
    case sessionRaiseRequested(sessionId: Int64)
    case sessionEnded(sessionId: Int64, reason: String)
    case appListUpdated([PhoneApp])
    case iconsUpdated
    case error(String)
}

// MARK: - Service 1, 15 & 17 wire types

private struct Service1Payload: Codable, Sendable {
    let ver: String
    let cmd: Int
    var view: Int?
    var reply: Int?
    var drawerMode: Bool?
    var lockscreenState: Int?
    var errorCode: Int?
    var resolution: Resolution?

    struct Resolution: Codable, Sendable {
        let width: Int
        let height: Int
    }
}

private struct Service15Envelope<DataBody: Encodable & Sendable>: Encodable, Sendable {
    let ver = "1"
    let cmd: Int
    let data: DataBody?
}

private struct Service15Inbound: Decodable, Sendable {
    let ver: String?
    let cmd: Int
    let data: Service15InboundData?
}

private struct Service15InboundData: Decodable, Sendable {
    let sessionId: Int64?
    let displayId: Int64?
    let pkg: String?
    let pkgName: String?
    let cmp: String?
    let shortcutId: String?
    let userId: Int?
    let source: Int?
    let width: Int?
    let height: Int?
    let webRTCData: String?
    let data: String?
    let state: Int?
    let reason: Int?
    let msg: String?
    let appName: String?
    let rotation: Int?
}

/// Exact Service 15 `cmd 1` peer start data (`docs/protocol/mirroring.md` & `app-streaming.md`).
/// Booleans `supportCustomDisplay` and `vrSupportUnfolded` must encode as `false`/`true`, never `0`/`1`.
public struct PeerStartData: Encodable, Sendable {
    public let pkg: String
    public let userId: Int
    public let width: Int
    public let height: Int
    public let phyWidth: Int
    public let phyHeight: Int
    public let displayWidth: Int
    public let displayHeight: Int
    public let displayDensity: Int
    public let displayScale: Double
    public let align: Int
    public let instanceId: Int64
    public let port: Int
    public let source: Int
    public let supportedMediaFormat: Int
    public let supportWebRTC: Int
    public let supportCustomDisplay: Bool
    public let vrSupportUnfolded: Bool
    public let cmp: String?
    public let shortcutId: String?

    public init(pkg: String, userId: Int = 0, cmp: String? = nil, shortcutId: String? = nil,
                source: Int = 0, width: Int = 1920, height: Int = 1080, instanceId: Int64)
    {
        self.pkg = pkg
        self.userId = userId
        self.width = width
        self.height = height
        self.phyWidth = Int((Double(width) * 344.0 / 1920.0).rounded())
        self.phyHeight = Int((Double(height) * 194.0 / 1080.0).rounded())
        self.displayWidth = width
        self.displayHeight = height
        self.displayDensity = 160
        self.displayScale = 1.0
        self.align = 0
        self.instanceId = instanceId
        self.port = 0
        self.source = source
        self.supportedMediaFormat = 1
        self.supportWebRTC = 1
        self.supportCustomDisplay = false
        self.vrSupportUnfolded = false
        let isView = pkg == "mirror" || pkg == "desktop" || pkg == "mobile"
        self.cmp = isView ? nil : (cmp ?? "")
        self.shortcutId = isView ? nil : shortcutId
    }
}

private struct WebRTCSDPBlob: Codable, Sendable {
    let type: String
    let sdp: String
}

private struct Service15AnswerData: Encodable, Sendable {
    let sessionId: Int64
    let error = 0
    let isWebRTC = 1
    let resize = 0
    let userId: Int
    let webRTCData: String
}

private struct WebRTCCandidateBlob: Codable, Sendable {
    let type: String
    let label: Int32
    let id: String?
    let candidate: String
}

private struct Service15CandidateData: Encodable, Sendable {
    let sessionId: Int64
    let type = "candidate"
    let userId: Int
    let pkg: String
    let data: String
}

private struct Service15StopData: Encodable, Sendable {
    let sessionId: Int64
    let error: Int
}

private struct EmptyService15Data: Encodable, Sendable {}

private struct Service17Inbound: Decodable, Sendable {
    let cmd: Int
    let port: UInt16?
    let fingerprint: String?
    let token: String?
    let apps: [PhoneApp]?
    let wpApps: [PhoneApp]?
}

private struct Service17RefreshRequest: Encodable, Sendable {
    let ver = "1"
    let cmd = 2
}

// MARK: - Screen Mirroring & App Streaming Service

/// Manages WebRTC screen mirroring (Service 1 & 15), PC → phone input (Service 16), and
/// app streaming / installed app discovery (Service 15 & 17).
public actor ScreenMirrorService: ServiceHandler {
    public nonisolated let services: Set<ServiceID> = [.viewSession, .appStream, .input, .appList]

    private struct ActiveSession {
        var snapshot: MirrorSessionSnapshot
        let userId: Int
        let bridge: WebRTCSessionBridge
        var candidateTask: Task<Void, Never>?
        var answered = false
        var capRequestedDisplays: Set<Int64> = []
    }

    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "Mirror")

    /// Stable per-process instance id; changing it makes the phone release all open sessions.
    private let instanceId: Int64 = max(1, Int64(Date().timeIntervalSince1970 * 1000))
    private let preferH264Only: Bool
    private let fexIconFetcher = FexIconFetcher()

    private var activeLink: (any PhoneLink)?
    private var sessions: [Int64: ActiveSession] = [:]
    private var installedApps: [PhoneApp] = []
    private var heartbeatTask: Task<Void, Never>?
    private var iconFetchTask: Task<Void, Never>?
    private var eventContinuations: [UUID: AsyncStream<MirrorEvent>.Continuation] = [:]

    public init(preferH264Only: Bool = true) {
        self.preferH264Only = preferH264Only
    }

    public func events() -> AsyncStream<MirrorEvent> {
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

    private func emit(_ event: MirrorEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    // MARK: ServiceHandler lifecycle

    public func linkDidVerify(_ link: any PhoneLink) async {
        activeLink = link
    }

    public func linkDidClose(_ link: any PhoneLink) async {
        guard activeLink?.linkID == link.linkID else { return }
        activeLink = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        iconFetchTask?.cancel()
        iconFetchTask = nil
        for sid in Array(sessions.keys) {
            closeSessionLocally(sid, reason: "Connection closed")
        }
        installedApps = []
        emit(.appListUpdated([]))
    }

    public func handle(_ frame: InboundFrame, on link: any PhoneLink) async {
        switch frame.service {
        case .viewSession:
            await handleService1(frame, on: link)
        case .appStream:
            await handleService15(frame, on: link)
        case .appList:
            await handleService17(frame, on: link)
        case .input:
            // Informational replies (cmd 2, 6, 8, 14) require no response.
            break
        default:
            break
        }
    }

    // MARK: Public controls

    public func startMirror() async throws(TransportError) {
        try await startView(.mirror)
    }

    public func startView(_ mode: MirrorViewMode) async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let start = Service1Payload(ver: "1.0.0", cmd: 1, view: mode.rawValue, reply: 0, drawerMode: false)
        try await link.send(.viewSession, start)
    }

    /// Starts Motorola Mobile Desktop (`view: 2`, `pkg: "desktop"`) at the requested resolution.
    public func startDesktop(width: Int = 1920, height: Int = 1080) async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let resMsg = Service1Payload(ver: "1.0.0", cmd: 33, resolution: .init(width: width, height: height))
        try await link.send(.viewSession, resMsg)
        try await startView(.desktop)
    }

    public func switchView(_ mode: MirrorViewMode) async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let msg = Service1Payload(ver: "1.0.0", cmd: 30, view: mode.rawValue)
        try await link.send(.viewSession, msg)
    }

    /// Sends Service 1 `cmd 20` (`lockscreenState: 1`) to blank/lock the physical phone screen while streaming.
    public func lockPhoneScreen() async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let msg = Service1Payload(ver: "1.0.0", cmd: 20, lockscreenState: 1)
        try await link.send(.viewSession, msg)
    }

    public func launchApp(_ app: PhoneApp) async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let startData = PeerStartData(
            pkg: app.pkg,
            userId: app.userId,
            cmp: app.cmp,
            source: 0,
            instanceId: instanceId
        )
        try await link.send(.appStream, Service15Envelope(cmd: 1, data: startData))
    }

    public func refreshAppList() async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        try await link.send(.appList, Service17RefreshRequest())
    }

    public func stopSession(_ sessionId: Int64) async {
        let link = activeLink
        closeSessionLocally(sessionId, reason: "Closed by user")
        if let link {
            try? await link.send(.appStream, Service15Envelope(cmd: 7, data: Service15StopData(sessionId: sessionId, error: 0)))
        }
    }

    public func bridge(for sessionId: Int64) -> WebRTCSessionBridge? {
        sessions[sessionId]?.bridge
    }

    public func snapshot(for sessionId: Int64) -> MirrorSessionSnapshot? {
        sessions[sessionId]?.snapshot
    }

    // MARK: Input forwarding helpers

    public func sendMouseMove(sessionId: Int64, x: Int, y: Int) async {
        guard let link = activeLink, let displayId = sessions[sessionId]?.snapshot.displayId else { return }
        try? await MirrorInputForwarder.sendMouseMove(displayId: displayId, x: x, y: y, on: link)
    }

    public func sendMouseButton(sessionId: Int64, button: Int, x: Int, y: Int, down: Bool) async {
        guard let link = activeLink, let displayId = sessions[sessionId]?.snapshot.displayId else { return }
        try? await MirrorInputForwarder.sendMouseButton(displayId: displayId, button: button,
                                                        x: x, y: y, down: down, on: link)
    }

    public func sendKey(sessionId: Int64, keyCode: Int, flags: Int, down: Bool) async {
        guard let link = activeLink, let displayId = sessions[sessionId]?.snapshot.displayId else { return }
        try? await MirrorInputForwarder.sendKey(displayId: displayId, keyCode: keyCode,
                                                flags: flags, down: down, on: link)
    }

    public func sendAndroidKey(sessionId: Int64, key: MirrorInputForwarder.AndroidKeyCode) async {
        guard let link = activeLink, let displayId = sessions[sessionId]?.snapshot.displayId else { return }
        try? await MirrorInputForwarder.sendAndroidKey(displayId: displayId, keycode: key, on: link)
    }

    // MARK: Service 1

    private func handleService1(_ frame: InboundFrame, on link: any PhoneLink) async {
        guard let msg = try? frame.decode(Service1Payload.self) else { return }
        switch msg.cmd {
        case 0:
            // Phone-started view (Screen share / Mobile desktop tile): reply cmd 1 with reply: 1.
            let view = msg.view ?? 1
            let accept = Service1Payload(ver: "1.0.0", cmd: 1, view: view, reply: 1, drawerMode: false)
            try? await link.send(.viewSession, accept)
        case 5, 11:
            let viewPackages: Set<String> = ["mirror", "desktop", "mobile"]
            for (sid, session) in sessions where viewPackages.contains(session.snapshot.packageName) {
                closeSessionLocally(sid, reason: msg.cmd == 11 ? "Phone error \(msg.errorCode ?? 0)" : "Phone stopped view")
            }
        default:
            break
        }
    }

    // MARK: Service 15

    private func handleService15(_ frame: InboundFrame, on link: any PhoneLink) async {
        guard let msg = try? frame.decode(Service15Inbound.self), let body = msg.data else { return }
        let pkg = body.pkg ?? ""

        switch msg.cmd {
        case 2:
            // Phone invites a stream (mirror after svc 1, app picker, notification open).
            let start = PeerStartData(
                pkg: pkg,
                userId: body.userId ?? 0,
                cmp: body.cmp,
                shortcutId: body.shortcutId,
                source: body.source ?? 1,
                instanceId: instanceId
            )
            try? await link.send(.appStream, Service15Envelope(cmd: 1, data: start))

        case 3:
            guard let sid = body.sessionId else { return }
            await handleOfferOrUpdate(sid: sid, body: body, on: link)

        case 20:
            guard let sid = body.sessionId, let session = sessions[sid], let jsonStr = body.data else {
                Self.logger.notice("Ignored remote cmd 20 (missing session or data) sid=\(body.sessionId ?? -1, privacy: .public)")
                return
            }
            guard let blob = try? JSONDecoder().decode(WebRTCCandidateBlob.self, from: Data(jsonStr.utf8)) else {
                Self.logger.error("Failed to decode remote cmd 20 candidate: \(jsonStr, privacy: .public)")
                return
            }
            Self.logger.notice("Received remote cmd 20 candidate for sid=\(sid, privacy: .public)")
            session.bridge.addRemoteCandidate(sdp: blob.candidate, sdpMLineIndex: blob.label, sdpMid: blob.id)

        case 8:
            let state = body.state ?? -1
            let targetSid = body.sessionId ?? body.displayId.flatMap { did in
                sessions.values.first(where: { $0.snapshot.displayId == did })?.snapshot.sessionId
            }
            guard let sid = targetSid else { return }
            if state == 1 {
                await learnDisplayIfNeeded(sid: sid, displayId: body.displayId, on: link)
            } else if state == 0 {
                let reason = body.msg ?? "Stopped (reason \(body.reason ?? 0))"
                closeSessionLocally(sid, reason: reason)
            }

        case 7:
            if let sid = body.sessionId {
                closeSessionLocally(sid, reason: "Phone closed session")
            }

        case 12, 14:
            if let did = body.displayId,
               let sid = sessions.values.first(where: { $0.snapshot.displayId == did })?.snapshot.sessionId
            {
                emit(.sessionRaiseRequested(sessionId: sid))
            }

        case 13:
            if let did = body.displayId,
               let sid = sessions.values.first(where: { $0.snapshot.displayId == did })?.snapshot.sessionId,
               var session = sessions[sid],
               let appName = body.appName, !appName.isEmpty
            {
                session.snapshot.title = appName
                sessions[sid] = session
                emit(.sessionUpdated(session.snapshot))
            }

        case 16:
            if let sid = body.sessionId {
                await learnDisplayIfNeeded(sid: sid, displayId: body.displayId, on: link)
            }

        default:
            break
        }
    }

    private func handleOfferOrUpdate(sid: Int64, body: Service15InboundData, on link: any PhoneLink) async {
        let pkg = body.pkg ?? "mirror"
        let userId = body.userId ?? 0

        if sessions[sid] == nil {
            guard body.webRTCData != nil else { return }
            let localIP = await link.localAddress()
            let allowedIPs = localIP.map { [$0] } ?? NetworkInterfaces.lanIPv4Addresses()
            let bridge = WebRTCSessionBridge(allowedLocalAddresses: allowedIPs)

            let title = titleForPackage(pkg)
            let snapshot = MirrorSessionSnapshot(
                sessionId: sid,
                packageName: pkg,
                title: title,
                displayId: body.displayId.flatMap { $0 >= 0 ? $0 : nil },
                width: body.width ?? 1080,
                height: body.height ?? 1920
            )
            let session = ActiveSession(snapshot: snapshot, userId: userId, bridge: bridge)
            sessions[sid] = session
            ensureHeartbeatRunning(on: link)
            emit(.sessionStarted(snapshot))
        } else if var existing = sessions[sid] {
            var changed = false
            if let newPkg = body.pkg, !newPkg.isEmpty, newPkg != existing.snapshot.packageName {
                existing.snapshot.packageName = newPkg
                existing.snapshot.title = titleForPackage(newPkg)
                changed = true
            }
            if let w = body.width, let h = body.height, w > 0, h > 0,
               (w != existing.snapshot.width || h != existing.snapshot.height)
            {
                existing.snapshot.width = w
                existing.snapshot.height = h
                changed = true
            }
            if changed {
                sessions[sid] = existing
                emit(.sessionUpdated(existing.snapshot))
            }
        }

        await learnDisplayIfNeeded(sid: sid, displayId: body.displayId, on: link)

        if let offerJSON = body.webRTCData,
           let session = sessions[sid], !session.answered,
           let offerBlob = try? JSONDecoder().decode(WebRTCSDPBlob.self, from: Data(offerJSON.utf8))
        {
            sessions[sid]?.answered = true
            do {
                let answerSDP = try await session.bridge.handleOffer(offerBlob.sdp, preferH264Only: preferH264Only)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                let answerBlobData = try encoder.encode(WebRTCSDPBlob(type: "answer", sdp: answerSDP))
                let answerPayload = Service15AnswerData(
                    sessionId: sid,
                    userId: userId,
                    webRTCData: String(decoding: answerBlobData, as: UTF8.self)
                )
                try await link.send(.appStream, Service15Envelope(cmd: 4, data: answerPayload))
                Self.logger.notice("Sent WebRTC cmd 4 answer for sid=\(sid, privacy: .public) pkg=\(pkg, privacy: .public)")
                if sessions[sid]?.candidateTask == nil {
                    sessions[sid]?.candidateTask = startCandidateForwarding(
                        sid: sid, userId: userId, pkg: pkg, bridge: session.bridge, on: link
                    )
                }
            } catch {
                Self.logger.error("WebRTC answer failed for \(pkg, privacy: .public): \(error, privacy: .public)")
                emit(.error("WebRTC answer failed for \(pkg): \(error)"))
                closeSessionLocally(sid, reason: "WebRTC negotiation failed")
            }
        }
    }

    private func startCandidateForwarding(
        sid: Int64, userId: Int, pkg: String, bridge: WebRTCSessionBridge, on link: any PhoneLink
    ) -> Task<Void, Never> {
        Task {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            for await candidate in bridge.localCandidates {
                guard !Task.isCancelled else { break }
                let blob = WebRTCCandidateBlob(type: "candidate", label: candidate.sdpMLineIndex,
                                                id: candidate.sdpMid, candidate: candidate.sdp)
                guard let blobData = try? encoder.encode(blob) else { continue }
                let payload = Service15CandidateData(
                    sessionId: sid, userId: userId, pkg: pkg,
                    data: String(decoding: blobData, as: UTF8.self)
                )
                try? await link.send(.appStream, Service15Envelope(cmd: 20, data: payload))
                Self.logger.notice("Sent local cmd 20 candidate for sid=\(sid, privacy: .public)")
            }
        }
    }

    private func learnDisplayIfNeeded(sid: Int64, displayId: Int64?, on link: any PhoneLink) async {
        guard let did = displayId, did >= 0, var session = sessions[sid] else { return }
        if session.snapshot.displayId != did {
            session.snapshot.displayId = did
        }
        let inserted = session.capRequestedDisplays.insert(did).inserted
        sessions[sid] = session
        if inserted {
            try? await MirrorInputForwarder.requestCapabilities(displayId: did, on: link)
            emit(.sessionUpdated(session.snapshot))
        }
    }

    private func ensureHeartbeatRunning(on link: any PhoneLink) {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { [weak self] in
            // First heartbeat must arrive within 35 s; re-arm every 30 s (`hb: 30`).
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                guard let self else { break }
                let stillActive = await self.sendHeartbeat(on: link)
                if !stillActive { break }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func sendHeartbeat(on link: any PhoneLink) async -> Bool {
        guard !sessions.isEmpty, activeLink?.linkID == link.linkID else {
            heartbeatTask = nil
            return false
        }
        let msg: Service15Envelope<EmptyService15Data> = Service15Envelope(cmd: 9, data: nil)
        try? await link.send(.appStream, msg)
        return true
    }

    private func closeSessionLocally(_ sid: Int64, reason: String) {
        guard let removed = sessions.removeValue(forKey: sid) else { return }
        removed.candidateTask?.cancel()
        removed.bridge.close()
        if sessions.isEmpty {
            heartbeatTask?.cancel()
            heartbeatTask = nil
        }
        emit(.sessionEnded(sessionId: sid, reason: reason))
    }

    // MARK: Service 17

    private func handleService17(_ frame: InboundFrame, on link: any PhoneLink) async {
        guard let msg = try? frame.decode(Service17Inbound.self), msg.cmd == 1 else { return }
        var combined = msg.apps ?? []
        if let work = msg.wpApps {
            combined.append(contentsOf: work)
        }
        installedApps = combined.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        emit(.appListUpdated(installedApps))

        if let port = msg.port, port > 0, let fp = msg.fingerprint, !fp.isEmpty {
            let token = msg.token ?? ""
            let fetcher = fexIconFetcher
            iconFetchTask?.cancel()
            iconFetchTask = Task { [weak self] in
                guard let host = await link.remoteAddress() else {
                    Self.logger.error("fex: missing phone remote IP for app icon download")
                    return
                }
                do {
                    let count = try await fetcher.fetchIcons(host: host, port: port,
                                                             fingerprintHex: fp, token: token)
                    guard !Task.isCancelled, let self else { return }
                    if count >= 0 {
                        await self.notifyIconsUpdated()
                    }
                } catch {
                    Self.logger.error("fex: icon download failed: \(error, privacy: .public)")
                }
            }
        }
    }

    private func notifyIconsUpdated() {
        emit(.iconsUpdated)
    }

    private func titleForPackage(_ pkg: String) -> String {
        switch pkg {
        case "mirror": "Phone Screen"
        case "desktop": "Mobile Desktop"
        case "mobile": "Virtual Phone"
        default: installedApps.first(where: { $0.pkg == pkg })?.name ?? pkg
        }
    }
}
