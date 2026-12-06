import AppKit
import Darwin
import Foundation

@main
enum ProxyMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = DockProxyDelegate()
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class DockProxyDelegate: NSObject, NSApplicationDelegate {
    private static let attachNotification = Notification.Name("com.smartconnectmac.proxy.attach")
    private static let closeNotification = Notification.Name("com.smartconnectmac.proxy.close")
    private static let focusNotification = Notification.Name("com.smartconnectmac.proxy.focus")
    private static let stopNotification = Notification.Name("com.smartconnectmac.proxy.stop")

    private let bundleId: String
    private let pkg: String
    private let appName: String
    private let userId: Int
    private let cmp: String?

    private var hostPID: pid_t?
    private var sessionId: Int64?
    private var launchedByHost = false
    private var closingByHost = false
    private var launchedAt = Date()
    private var hostWatchTimer: Timer?
    private var launchTimeoutTimer: Timer?
    private var observers: [any NSObjectProtocol] = []

    override init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let config = info["SmartConnectAppConfig"] as? [String: Any] ?? [:]

        self.bundleId = Bundle.main.bundleIdentifier ?? ""
        self.pkg = (config["pkg"] as? String) ?? ""
        self.appName = (config["name"] as? String) ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "Phone App"
        self.userId = (config["userId"] as? NSNumber)?.intValue ?? 0
        let rawCmp = config["cmp"] as? String
        self.cmp = (rawCmp?.isEmpty == false) ? rawCmp : nil

        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--managed-by-host"), idx + 1 < args.count,
           let pidVal = Int32(args[idx + 1])
        {
            self.hostPID = pidVal
            self.launchedByHost = true
        }
        if let idx = args.firstIndex(of: "--session-id"), idx + 1 < args.count,
           let sidVal = Int64(args[idx + 1])
        {
            self.sessionId = sidVal
        }

        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchedAt = Date()
        registerDistributedObservers()

        if launchedByHost {
            startHostWatchdog()
        } else {
            openLaunchURL()
            launchTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 25.0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.sessionId == nil else { return }
                    self.closingByHost = true
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if launchedByHost && Date().timeIntervalSince(launchedAt) < 0.4 {
            return
        }
        focusOrLaunch()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        focusOrLaunch()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !closingByHost, let sid = sessionId {
            DistributedNotificationCenter.default().postNotificationName(
                Self.stopNotification,
                object: pkg,
                userInfo: [
                    "sessionId": NSNumber(value: sid),
                    "pkg": pkg,
                    "bundleId": bundleId,
                ],
                deliverImmediately: true
            )
        }
        return .terminateNow
    }

    // MARK: - Helpers

    private func registerDistributedObservers() {
        let dnc = DistributedNotificationCenter.default()

        let attachObs = dnc.addObserver(
            forName: Self.attachNotification,
            object: bundleId,
            queue: .main
        ) { [weak self] note in
            let sidNum = note.userInfo?["sessionId"] as? NSNumber
            let hostNum = note.userInfo?["hostPid"] as? NSNumber
            MainActor.assumeIsolated {
                guard let self else { return }
                if let sid = sidNum?.int64Value {
                    self.sessionId = sid
                }
                if let pid = hostNum?.int32Value {
                    self.hostPID = pid
                    self.startHostWatchdog()
                }
                self.launchTimeoutTimer?.invalidate()
                self.launchTimeoutTimer = nil
            }
        }

        let closeObs = dnc.addObserver(
            forName: Self.closeNotification,
            object: bundleId,
            queue: .main
        ) { [weak self] note in
            let targetSid = (note.userInfo?["sessionId"] as? NSNumber)?.int64Value
            MainActor.assumeIsolated {
                guard let self else { return }
                if targetSid == nil || self.sessionId == nil || targetSid == self.sessionId {
                    self.closingByHost = true
                    NSApplication.shared.terminate(nil)
                }
            }
        }

        observers = [attachObs, closeObs]
    }

    private func startHostWatchdog() {
        guard hostWatchTimer == nil, let pid = hostPID, pid > 0 else { return }
        hostWatchTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pid = self.hostPID else { return }
                let alive = Darwin.kill(pid, 0) == 0 || errno == EPERM
                if !alive {
                    self.closingByHost = true
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    private func focusOrLaunch() {
        if let sid = sessionId {
            DistributedNotificationCenter.default().postNotificationName(
                Self.focusNotification,
                object: pkg,
                userInfo: [
                    "sessionId": NSNumber(value: sid),
                    "pkg": pkg,
                    "bundleId": bundleId,
                ],
                deliverImmediately: true
            )
        } else if !launchedByHost {
            openLaunchURL()
        }
    }

    private func openLaunchURL() {
        guard !pkg.isEmpty else { return }
        var components = URLComponents()
        components.scheme = "smartconnectmac"
        components.host = "launch"
        var items = [
            URLQueryItem(name: "pkg", value: pkg),
            URLQueryItem(name: "name", value: appName),
            URLQueryItem(name: "userId", value: String(userId)),
        ]
        if let cmp, !cmp.isEmpty {
            items.append(URLQueryItem(name: "cmp", value: cmp))
        }
        components.queryItems = items
        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
    }
}
