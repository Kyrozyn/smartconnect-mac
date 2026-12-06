import Darwin
import Foundation
import NetFS
import os
import Synchronization

public enum PhoneMountState: Sendable, Equatable {
    case unmounted
    case mounting
    case mounted(url: URL, volumeName: String)
    case error(String)
}

private struct StationEnvelope: Encodable, Sendable {
    let ver = "1.0"
    let cmd: Int
    let data: String
}

private struct StationInbound: Decodable, Sendable {
    let cmd: Int?
    let data: String?
}

private struct FileStationReply: Decodable, Sendable {
    let type: Int?
    let path: String?
    let ip: String?
    let fp: String?
    let port: FlexibleInt?
    let nfsport: FlexibleInt?

    struct FlexibleInt: Decodable, Sendable {
        let value: UInt16

        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let num = try? c.decode(Int.self), let u = UInt16(exactly: num) {
                value = u
            } else if let str = try? c.decode(String.self), let num = Int(str), let u = UInt16(exactly: num) {
                value = u
            } else {
                value = 0
            }
        }
    }
}

/// Manages Service 168 File Station handshakes, pure-Swift mutual-TLS NFSv3 access,
/// the localhost plain-TCP NFSv3 proxy, and automatic macOS Finder volume mounting (`nfs://`).
public actor PhoneFilesService: ServiceHandler, NFSRPCUpstream {
    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "PhoneFiles")

    public nonisolated let services: Set<ServiceID> = [.fileStation]

    private let identity: DeviceIdentity
    private let usbTransport: USBTransportService
    private let nfsClient: NFSv3Client
    private var nfsProxyServer: NFSLocalProxyServer?

    private var activeLink: (any PhoneLink)?
    private var autoMountEnabled = true
    private var mountState: PhoneMountState = .unmounted
    private var pendingHandshakeContinuations: [CheckedContinuation<FileStationReply, any Error>] = []
    private var autoMountTask: Task<Void, Never>?
    private let mountedVolumePath = Mutex<String?>(nil)
    private var eventContinuations: [UUID: AsyncStream<PhoneMountState>.Continuation] = [:]

    public init(identity: DeviceIdentity, usbTransport: USBTransportService) {
        self.identity = identity
        self.usbTransport = usbTransport
        self.nfsClient = NFSv3Client(identity: identity)
    }

    public func events() -> AsyncStream<PhoneMountState> {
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

    private func updateState(_ newState: PhoneMountState) {
        mountState = newState
        for cont in eventContinuations.values {
            cont.yield(newState)
        }
    }

    public func setAutoMount(_ enabled: Bool) {
        autoMountEnabled = enabled
    }

    public func currentState() -> PhoneMountState {
        mountState
    }

    public func linkDidVerify(_ link: any PhoneLink) async {
        activeLink = link
        guard autoMountEnabled else { return }
        autoMountTask?.cancel()
        autoMountTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.mountNow()
            guard !Task.isCancelled, let self else { return }
            if case .error = await self.currentState(), await self.activeLink?.linkID == link.linkID {
                Self.logger.notice("Auto-mount failed on first attempt; retrying in 2s")
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, await self.activeLink?.linkID == link.linkID else { return }
                await self.mountNow()
            }
        }
    }

    public func linkDidClose(_ link: any PhoneLink) async {
        guard activeLink?.linkID == link.linkID else { return }
        activeLink = nil
        autoMountTask?.cancel()
        autoMountTask = nil
        failPendingHandshakes(with: NFSError.notConnected)
        await unmount()
    }

    public func handle(_ frame: InboundFrame, on link: any PhoneLink) async {
        guard let inbound = try? frame.decode(StationInbound.self) else { return }
        if inbound.cmd == 1001,
           let rawData = inbound.data,
           let reply = try? JSONDecoder().decode(FileStationReply.self, from: Data(rawData.utf8)),
           reply.type == 1
        {
            let waiters = pendingHandshakeContinuations
            pendingHandshakeContinuations.removeAll()
            for cont in waiters {
                cont.resume(returning: reply)
            }
        }
    }

    public func mountNow() async {
        guard let link = activeLink else {
            updateState(.error("Not connected to phone"))
            return
        }
        if case .mounted = mountState { return }
        if case .mounting = mountState { return }

        updateState(.mounting)
        Self.logger.notice("Starting auto-mount for \(link.phone.deviceName, privacy: .public)")
        do {
            try await connectNFSSession(on: link)

            let volumeName = Self.sanitizedVolumeName(for: link.phone.deviceName)
            await Task.detached {
                Self.unmountStalePhoneMounts(volumeName: volumeName)
            }.value

            let proxy = NFSLocalProxyServer(upstream: self, exportAlias: "/\(volumeName)")
            self.nfsProxyServer = proxy
            let proxyPort = try await proxy.start()
            Self.logger.notice("NFS proxy listening on port \(proxyPort, privacy: .public); calling mountNFSVolume")

            let mountedURL = try await Self.mountNFSVolume(port: proxyPort, volumeName: volumeName)
            mountedVolumePath.withLock { $0 = mountedURL.path }
            updateState(.mounted(url: mountedURL, volumeName: volumeName))
            Self.logger.notice("Mounted phone storage in Finder at \(mountedURL.path, privacy: .public)")
        } catch {
            await cleanupMountAndSockets()
            Self.logger.error("Phone files mount failed: \(String(describing: error), privacy: .public)")
            updateState(.error("\(error)"))
        }
    }

    public func unmount() async {
        await cleanupMountAndSockets()
        updateState(.unmounted)
    }

    /// Synchronously attempts to unmount an active Finder volume during app termination.
    public nonisolated func emergencyUnmountSync() {
        guard let path = mountedVolumePath.withLock({ val in
            let current = val
            val = nil
            return current
        }) else { return }
        Self.runUmount(atPath: path)
    }

    // MARK: - NFSRPCUpstream (with transparent NFS reconnect)

    public func currentExportPath() async -> String {
        await nfsClient.currentExportPath()
    }

    public func cachedRootHandle() async -> Data? {
        await nfsClient.currentRootHandle()
    }

    public func forwardRPC(program: UInt32, version: UInt32, procedure: UInt32, args: Data) async throws -> Data {
        try await withReconnect {
            try await self.nfsClient.forwardRawRPC(
                program: program,
                version: version,
                procedure: procedure,
                args: args
            )
        }
    }

    // MARK: - Handshake & Session Management

    private func withReconnect<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            if case NFSError.nfsStatus(let code) = error, code != 70 {
                throw error
            }
            if case NFSError.invalidPath = error {
                throw error
            }
            guard let link = activeLink else { throw error }
            try await connectNFSSession(on: link)
            return try await operation()
        }
    }

    private func connectNFSSession(on link: any PhoneLink) async throws {
        Self.logger.notice("Sending Service 168 cmd=1001 File Station handshake")
        let reply = try await performHandshake(on: link)
        guard let nfsPort = reply.nfsport?.value, nfsPort > 0,
              let fp = reply.fp, !fp.isEmpty
        else {
            throw NFSError.protocolError("Invalid File Station reply from phone")
        }

        let mountPort = reply.port?.value ?? 0
        let exportPath = (reply.path?.isEmpty == false) ? reply.path! : "/sdcard"
        let linkRemote = await link.remoteAddress()
        let rawIP = reply.ip ?? linkRemote ?? "127.0.0.1"
        Self.logger.notice("File Station reply ip=\(rawIP, privacy: .public) mountPort=\(mountPort, privacy: .public) nfsPort=\(nfsPort, privacy: .public) path=\(exportPath, privacy: .public)")

        var targetHost = rawIP
        var targetNFS = nfsPort
        var targetMount = mountPort

        if rawIP == "127.0.0.1" || linkRemote == "127.0.0.1" {
            if let fwdNFS = await usbTransport.forwardRemotePort(nfsPort) {
                targetHost = "127.0.0.1"
                targetNFS = fwdNFS
                if mountPort > 0, let fwdMnt = await usbTransport.forwardRemotePort(mountPort) {
                    targetMount = fwdMnt
                } else {
                    targetMount = 0
                }
            }
        }

        try await nfsClient.connect(
            host: targetHost,
            mountPort: targetMount,
            nfsPort: targetNFS,
            exportPath: exportPath,
            serverFingerprint: fp
        )
    }

    private func performHandshake(on link: any PhoneLink) async throws -> FileStationReply {
        let fpHex = identity.tls.fingerprintHex.uppercased()
        let handshakeObj: [String: Any] = [
            "type": 0,
            "dt2type": 2,
            "nfs_dependency": 24,
            "fp": fpHex,
        ]
        let innerData = try JSONSerialization.data(withJSONObject: handshakeObj)
        let innerString = String(decoding: innerData, as: UTF8.self)
        let frame = StationEnvelope(cmd: 1001, data: innerString)

        return try await withCheckedThrowingContinuation { continuation in
            pendingHandshakeContinuations.append(continuation)
            Task {
                do {
                    try await link.send(.fileStation, frame)
                } catch {
                    self.failPendingHandshakes(with: error)
                    return
                }
                try? await Task.sleep(for: .seconds(10))
                self.failPendingHandshakes(with: NFSError.protocolError("File Station handshake timed out"))
            }
        }
    }

    private func failPendingHandshakes(with error: any Error) {
        let waiters = pendingHandshakeContinuations
        pendingHandshakeContinuations.removeAll()
        for cont in waiters {
            cont.resume(throwing: error)
        }
    }

    private func cleanupMountAndSockets() async {
        let currentMountPath = mountedVolumePath.withLock { val in
            let p = val
            val = nil
            return p
        }
        if let currentMountPath {
            await Task.detached {
                Self.runUmount(atPath: currentMountPath)
            }.value
        }
        await nfsProxyServer?.stop()
        nfsProxyServer = nil
        await nfsClient.disconnect()
        await usbTransport.removeAllForwardedPorts()
    }

    // MARK: - Native Finder Mounting

    static func sanitizedVolumeName(for deviceName: String) -> String {
        let cleaned = deviceName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Phone" : "Phone - \(cleaned)"
    }

    static func makeNetFSURL(port: UInt16, volumeName: String) -> URL? {
        let encodedVolume = volumeName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "Phone"
        let opts = "vers=3,tcp,port=\(port),mountport=\(port),nolocks,noresvport,soft,intr,rsize=65536,wsize=65536,noowners"
        return URL(string: "nfs://127.0.0.1/\(encodedVolume)?options=\(opts)")
    }

    private nonisolated static func unmountStalePhoneMounts(volumeName: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/mount")
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        guard (try? proc.run()) != nil else { return }
        let raw = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()

        for line in raw.split(whereSeparator: \.isNewline) {
            let s = String(line)
            guard s.contains("127.0.0.1"),
                  s.contains(" (nfs") || s.contains(" (webdav"),
                  let onRange = s.range(of: " on "),
                  let parenRange = s.range(of: " (", range: onRange.upperBound..<s.endIndex)
            else { continue }
            let mountPath = String(s[onRange.upperBound..<parenRange.lowerBound])
            if mountPath == "/Volumes/127.0.0.1"
                || mountPath == "/Volumes/\(volumeName)"
                || mountPath.contains("/SmartConnectMac/Mounts/")
            {
                runUmount(atPath: mountPath)
            }
        }
    }

    static func mountNFSVolume(port: UInt16, volumeName: String) async throws -> URL {
        guard let nfsURL = makeNetFSURL(port: port, volumeName: volumeName) else {
            throw NFSError.invalidPath("Invalid NFS localhost URL")
        }

        return try await Task.detached {
            // 1. Prefer NetFSMountURLSync so Finder natively creates `/Volumes/Phone - <Name>`.
            let openOpts = NSMutableDictionary()
            openOpts[kNAUIOptionKey] = kNAUIOptionNoUI
            openOpts[kNetFSAllowLoopbackKey] = true
            openOpts[kNetFSUseGuestKey] = true

            let mountOpts = NSMutableDictionary()
            mountOpts[kNetFSSoftMountKey] = true
            mountOpts[kNetFSDisplayNameKey] = volumeName
            mountOpts[kNetFSMountFlagsKey] = MNT_IGNORE_OWNERSHIP

            var mountpointsRef: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(
                nfsURL as CFURL,
                nil,
                nil,
                nil,
                openOpts,
                mountOpts,
                &mountpointsRef
            )
            if status == 0,
               let paths = mountpointsRef?.takeRetainedValue() as? [String],
               let firstPath = paths.first
            {
                return URL(fileURLWithPath: firstPath, isDirectory: true)
            }

            // 2. Fallback to `/sbin/mount_nfs` in Application Support (works without root privileges).
            let safeName = volumeName
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            let mountDir = baseDir
                .appendingPathComponent("SmartConnectMac", isDirectory: true)
                .appendingPathComponent("Mounts", isDirectory: true)
                .appendingPathComponent(safeName, isDirectory: true)
            try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)

            let optArg = "vers=3,tcp,port=\(port),mountport=\(port),nolocks,noresvport,soft,intr,rsize=65536,wsize=65536,noowners"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/sbin/mount_nfs")
            proc.arguments = ["-o", optArg, "127.0.0.1:/\(volumeName)", mountDir.path]
            let errPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let errText = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                throw NFSError.protocolError("mount_nfs failed (NetFS=\(status)): \(errText)")
            }
            return mountDir
        }.value
    }

    private nonisolated static func runUmount(atPath path: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/umount")
        proc.arguments = ["-f", path]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()

        let appSupportMarker = "/SmartConnectMac/Mounts/"
        if path.contains(appSupportMarker) {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
}
