import Dispatch
import Foundation
import Network
import os

public enum TransportChangeEvent: Sendable {
    case adbDeviceConnected(serial: String)
    case adbDeviceDisconnected
    case networkPathChanged
}

/// Watches macOS network interface transitions (Wi-Fi, Direct Wi-Fi, USB Ethernet/Tethering)
/// and manages automatic `adb reverse` / `adb forward` tunnels when an Android device is plugged in over USB.
public actor USBTransportService {
    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "USBTransport")

    private let controlPort: UInt16
    private var pathMonitor: NWPathMonitor?
    private var pollTask: Task<Void, Never>?
    private var adbBinaryPath: String?
    private var activeSerial: String?
    private var reverseReady = false
    private var lastPolicySnapshot: NetworkPolicyAddresses?
    private var forwardedPorts: [(serial: String, localPort: UInt16)] = []
    private var eventContinuations: [UUID: AsyncStream<TransportChangeEvent>.Continuation] = [:]

    public init(controlPort: UInt16 = PeerConstants.defaultControlPort) {
        self.controlPort = controlPort
    }

    public func events() -> AsyncStream<TransportChangeEvent> {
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

    private func emit(_ event: TransportChangeEvent) {
        for cont in eventContinuations.values {
            cont.yield(event)
        }
    }

    public func isADBReady() -> Bool {
        activeSerial != nil && reverseReady
    }

    public func currentSerial() -> String? {
        activeSerial
    }

    public func start() {
        if pathMonitor == nil {
            lastPolicySnapshot = NetworkInterfaces.policyAddresses(includeADBProxy: isADBReady())
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in
                guard let self else { return }
                Task { await self.handlePathChanged() }
            }
            pathMonitor = monitor
            monitor.start(queue: DispatchQueue(label: "com.smartconnectmac.path-monitor", qos: .utility))
        }

        if pollTask == nil {
            adbBinaryPath = Self.locateADB()
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.pollADB()
                    try? await Task.sleep(for: .seconds(4))
                }
            }
        }
    }

    public func stop() async {
        pollTask?.cancel()
        pollTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        await removeAllForwardedPorts()
        activeSerial = nil
        reverseReady = false
    }

    /// Forwards a phone localhost/LAN port to an ephemeral local TCP port over ADB USB.
    public func forwardRemotePort(_ remotePort: UInt16) async -> UInt16? {
        guard remotePort > 0, let adb = adbBinaryPath ?? Self.locateADB(), let serial = activeSerial else {
            return nil
        }
        adbBinaryPath = adb
        let output = await Task.detached {
            Self.runCommand(adb, arguments: ["-s", serial, "forward", "tcp:0", "tcp:\(remotePort)"])
        }.value
        guard let output,
              let line = output.stdout.split(whereSeparator: \.isNewline).first,
              let localPort = UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)),
              output.exitCode == 0
        else {
            Self.logger.warning("Failed to forward USB remote port \(remotePort, privacy: .public)")
            return nil
        }
        forwardedPorts.append((serial: serial, localPort: localPort))
        Self.logger.notice("ADB forwarded localhost:\(localPort, privacy: .public) -> phone:\(remotePort, privacy: .public)")
        return localPort
    }

    public func removeAllForwardedPorts() async {
        let tracked = forwardedPorts
        forwardedPorts.removeAll()
        guard !tracked.isEmpty, let adb = adbBinaryPath ?? Self.locateADB() else { return }
        await Task.detached {
            for item in tracked {
                _ = Self.runCommand(adb, arguments: ["-s", item.serial, "forward", "--remove", "tcp:\(item.localPort)"])
            }
        }.value
    }

    // MARK: - Private Monitoring

    private func handlePathChanged() {
        let current = NetworkInterfaces.policyAddresses(includeADBProxy: isADBReady())
        if current != lastPolicySnapshot {
            lastPolicySnapshot = current
            emit(.networkPathChanged)
        }
    }

    private func pollADB() async {
        let adb = adbBinaryPath ?? Self.locateADB()
        adbBinaryPath = adb
        guard let adb else {
            if activeSerial != nil {
                activeSerial = nil
                reverseReady = false
                emit(.adbDeviceDisconnected)
            }
            return
        }

        let port = controlPort
        let result = await Task.detached { () -> (serial: String?, reverseOK: Bool) in
            guard let list = Self.runCommand(adb, arguments: ["devices"]), list.exitCode == 0 else {
                return (nil, false)
            }
            let serial = Self.firstConnectedSerial(in: list.stdout)
            guard let serial else {
                return (nil, false)
            }
            let rev = Self.runCommand(adb, arguments: ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
            return (serial, rev?.exitCode == 0)
        }.value

        let previousSerial = activeSerial
        let previousReverse = reverseReady
        activeSerial = result.serial
        reverseReady = result.reverseOK

        if let serial = result.serial {
            if previousSerial != serial || (!previousReverse && result.reverseOK) {
                Self.logger.notice("USB ADB device ready (\(serial, privacy: .public)), reverse=\(result.reverseOK, privacy: .public)")
                emit(.adbDeviceConnected(serial: serial))
            }
        } else if previousSerial != nil {
            await removeAllForwardedPorts()
            Self.logger.notice("USB ADB device disconnected")
            emit(.adbDeviceDisconnected)
        }
    }

    private nonisolated static func locateADB() -> String? {
        let homeADB = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Android/sdk/platform-tools/adb").path
        let candidates = [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/usr/bin/adb",
            homeADB,
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private nonisolated static func firstConnectedSerial(in adbDevicesOutput: String) -> String? {
        for rawLine in adbDevicesOutput.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[1] == "device" {
                return String(parts[0])
            }
        }
        return nil
    }

    private nonisolated static func runCommand(
        _ executable: String,
        arguments: [String]
    ) -> (exitCode: Int32, stdout: String)? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
