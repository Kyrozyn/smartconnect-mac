import AppKit
import Foundation
import Observation
import SmartConnectKit

@Observable
public final class AppModel {
    public enum ConnectionStatus: Sendable, Equatable {
        case starting
        case listening(port: UInt16)
        case connected(PairedPhone)
        case waking(String)
        case error(String)

        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        public var label: String {
            switch self {
            case .starting: "Starting server…"
            case .listening(let port): "Listening on port \(port)"
            case .connected(let phone): "Connected to \(phone.deviceName)"
            case .waking(let name): "Waking \(name)…"
            case .error(let message): "Error: \(message)"
            }
        }
    }

    public enum SettingsTab: String, Hashable, Sendable {
        case about
        case test
    }

    public var status: ConnectionStatus = .starting
    public var pairedPhones: [PairedPhone] = []
    public var qrPayload: String?
    public var showingQR = false
    public var activeSessions: [MirrorSessionSnapshot] = []
    public var installedApps: [PhoneApp] = []
    public var appSearchQuery = ""
    public var clipboardSyncEnabled = true
    public var notificationMirrorEnabled = true
    public var notificationAuthStatus: NotificationAuthStatus = .unknown
    public var notificationAuthError: String?
    public var latestOpenedSessionID: Int64?
    public var focusedSessionID: Int64?
    public var pinnedBundleIDs: Set<String> = []
    public var selectedSettingsTab: SettingsTab = .about
    public var testNotificationFeedback: String?
    public var testNotificationSucceeded: Bool?
    public var connectionTransport: ConnectionTransport = .wifi
    public var mountState: PhoneMountState = .unmounted
    public var autoMountFilesEnabled = true
    public var adbUSBConnected = false
    public var iconRevision = 0

    public let mirrorService: ScreenMirrorService
    private let clipboardService: ClipboardService
    private let notificationService: NotificationService
    private let multiplexer: ServiceMultiplexer
    private let pairingStore: PairingStore
    private let usbTransport = USBTransportService()
    private var server: SmartConnectServer?
    private var mdnsDiscovery: MDNSDiscoveryService?
    private var bleWake: BLEWakeService?
    private var filesService: PhoneFilesService?
    private var pendingOpenFinderOnMount = false
    private var sessionBridges: [Int64: WebRTCSessionBridge] = [:]
    private var sessionWindows: [Int64: NSWindow] = [:]
    private var sessionProxyBundleIDs: [Int64: String] = [:]
    private var proxyObservers: [any NSObjectProtocol] = []
    private var eventTasks: [Task<Void, Never>] = []
    private var reconnectTask: Task<Void, Never>?
    private var wakeResetTask: Task<Void, Never>?
    private var iconImageCache: [String: NSImage] = [:]
    private var badgedIconCache: [String: NSImage] = [:]
    private var pendingLaunchApp: PhoneApp?
    private var started = false

    public init() {
        self.mirrorService = ScreenMirrorService(preferH264Only: true)
        self.clipboardService = ClipboardService()
        self.notificationService = NotificationService()
        self.multiplexer = ServiceMultiplexer()
        self.pairingStore = PairingStore()
        self.pairedPhones = pairingStore.all
        self.pinnedBundleIDs = PhoneAppDockPinner.pinnedBundleIdentifiers()
    }

    public var filteredApps: [PhoneApp] {
        let query = appSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return installedApps }
        return installedApps.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.pkg.localizedCaseInsensitiveContains(query)
        }
    }

    public func bridge(for sessionId: Int64) -> WebRTCSessionBridge? {
        sessionBridges[sessionId]
    }

    public func iconImage(for app: PhoneApp) -> NSImage? {
        let _ = iconRevision
        let key = AppIconCache.iconFileName(for: app)
        if let cached = iconImageCache[key] {
            return cached
        }
        guard let url = AppIconCache.iconURL(for: app),
              let image = NSImage(contentsOf: url)
        else { return nil }
        iconImageCache[key] = image
        return image
    }

    public func app(for session: MirrorSessionSnapshot) -> PhoneApp? {
        let pkg = session.packageName
        guard pkg != "mirror", pkg != "mobile", pkg != "desktop", !pkg.isEmpty else {
            return nil
        }
        if let matched = installedApps.first(where: { $0.pkg == pkg }) {
            return matched
        }
        return PhoneApp(pkg: pkg, name: session.title)
    }

    public func dockIcon(for session: MirrorSessionSnapshot?) -> NSImage {
        let _ = iconRevision
        guard let session else {
            if let cached = badgedIconCache["default"] { return cached }
            let rendered = AppIconRenderer.defaultPhoneNSImage()
            badgedIconCache["default"] = rendered
            return rendered
        }
        if session.packageName == "desktop" {
            if let cached = badgedIconCache["desktop"] { return cached }
            let rendered = AppIconRenderer.desktopPhoneNSImage()
            badgedIconCache["desktop"] = rendered
            return rendered
        }
        if let targetApp = app(for: session) {
            let rawIcon = iconImage(for: targetApp)
            let cacheKey = "app:\(targetApp.pkg):\(targetApp.userId):\(iconRevision):\(rawIcon != nil)"
            if let cached = badgedIconCache[cacheKey] {
                return cached
            }
            let rendered = AppIconRenderer.phoneBadgedNSImage(base: rawIcon)
            badgedIconCache[cacheKey] = rendered
            return rendered
        }
        if let cached = badgedIconCache["default"] { return cached }
        let rendered = AppIconRenderer.defaultPhoneNSImage()
        badgedIconCache["default"] = rendered
        return rendered
    }

    public func syncDockPresence() {
        if NSApplication.shared.activationPolicy() != .accessory {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
        NSApplication.shared.applicationIconImage = dockIcon(for: nil)
    }

    public func registerWindow(_ window: NSWindow?, for sessionId: Int64) {
        if let window {
            sessionWindows[sessionId] = window
        } else {
            sessionWindows.removeValue(forKey: sessionId)
        }
    }

    public func focusSession(_ sessionId: Int64) {
        focusedSessionID = sessionId
        NSApplication.shared.activate()
        if let window = sessionWindows[sessionId] {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        } else {
            latestOpenedSessionID = sessionId
        }
    }

    public func sessionFocused(_ sessionId: Int64) {
        focusedSessionID = sessionId
    }

    public func isPinnedToDock(_ app: PhoneApp) -> Bool {
        pinnedBundleIDs.contains(PhoneAppDockPinner.bundleIdentifier(for: app))
    }

    public func togglePinToDock(_ app: PhoneApp) {
        if isPinnedToDock(app) {
            PhoneAppDockPinner.unpinFromDock(app)
            pinnedBundleIDs = PhoneAppDockPinner.pinnedBundleIdentifiers()
        } else {
            let icon = iconImage(for: app)
            Task {
                do {
                    try await PhoneAppDockPinner.pinToDock(app, icon: icon)
                } catch {
                    status = .error("Pin to Dock failed: \(error)")
                }
                pinnedBundleIDs = PhoneAppDockPinner.pinnedBundleIdentifiers()
            }
        }
    }

    public func terminateAllDockProxies() {
        PhoneAppDockPinner.terminateAllManagedProxies(bundleIDs: Set(sessionProxyBundleIDs.values))
        filesService?.emergencyUnmountSync()
    }

    public func openPhoneFilesInFinder() {
        switch mountState {
        case .mounted(let url, _):
            openFolderInFinder(url)
        case .mounting:
            pendingOpenFinderOnMount = true
        case .unmounted, .error:
            pendingOpenFinderOnMount = true
            mountPhoneFiles()
        }
    }

    private func openFolderInFinder(_ url: URL) {
        let path = url.path
        Task.detached {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = [path]
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    public func mountPhoneFiles() {
        guard let filesService else { return }
        Task {
            await filesService.mountNow()
        }
    }

    public func unmountPhoneFiles() {
        pendingOpenFinderOnMount = false
        guard let filesService else { return }
        Task {
            await filesService.unmount()
        }
    }

    public func setAutoMountFiles(_ enabled: Bool) {
        autoMountFilesEnabled = enabled
        guard let filesService else { return }
        Task {
            await filesService.setAutoMount(enabled)
        }
    }

    public func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "smartconnectmac",
              url.host?.lowercased() == "launch" || url.path == "/launch",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return }

        let items = components.queryItems ?? []
        let pkg = items.first(where: { $0.name == "pkg" })?.value ?? ""
        guard !pkg.isEmpty else { return }

        let name = items.first(where: { $0.name == "name" })?.value ?? pkg
        let cmp = items.first(where: { $0.name == "cmp" })?.value
        let userId = items.first(where: { $0.name == "userId" })?.value.flatMap(Int.init) ?? 0

        startIfNeeded()

        if let existing = activeSessions.first(where: { $0.packageName == pkg }) {
            let descriptor = PhoneAppDockPinner.descriptor(for: existing, matchedApp: app(for: existing))
            sessionProxyBundleIDs[existing.sessionId] = descriptor.bundleId
            Task {
                await PhoneAppDockPinner.startOrAttachProxy(
                    for: descriptor,
                    icon: app(for: existing).flatMap { iconImage(for: $0) },
                    isDesktop: existing.packageName == "desktop",
                    isGenericPhone: existing.packageName == "mirror" || existing.packageName == "mobile",
                    sessionId: existing.sessionId
                )
            }
            focusSession(existing.sessionId)
            return
        }

        let targetApp = installedApps.first(where: { $0.pkg == pkg && $0.userId == userId })
            ?? PhoneApp(pkg: pkg, name: name, userId: userId, cmp: cmp)

        if status.isConnected {
            launchApp(targetApp)
        } else {
            pendingLaunchApp = targetApp
            if let phone = pairedPhones.first {
                wakePhone(phone)
            }
        }
    }

    public func startIfNeeded() {
        guard !started else { return }
        started = true
        syncDockPresence()
        observeProxyNotifications()

        Task {
            do {
                let identity = try DeviceIdentity.loadOrCreate()
                let files = PhoneFilesService(identity: identity, usbTransport: usbTransport)
                self.filesService = files

                await multiplexer.register(clipboardService)
                await multiplexer.register(notificationService)
                await multiplexer.register(mirrorService)
                await multiplexer.register(files)

                let srv = SmartConnectServer(identity: identity, pairingStore: pairingStore,
                                             multiplexer: multiplexer)
                let usb = usbTransport
                await srv.setTransportProviders(
                    includeADBProxy: { await usb.isADBReady() },
                    hotspotActive: { false }
                )
                let mdns = MDNSDiscoveryService(identity: identity, pairingStore: pairingStore)
                let ble = BLEWakeService(identity: identity)

                self.server = srv
                self.mdnsDiscovery = mdns
                self.bleWake = ble

                observeServerEvents(srv)
                observeMirrorEvents()
                observeFilesEvents(files)
                observeUSBTransportEvents()

                try await srv.start()
                await mdns.start()
                await usb.start()
                refreshQR()

                Task {
                    await requestNotificationAuthorizationOnStartup()
                }
            } catch {
                status = .error("\(error)")
            }
        }
    }

    public func refreshQR() {
        guard let server else { return }
        Task {
            let includeADB = await usbTransport.isADBReady()
            if let (_, payload) = try? await server.rotatePairingToken(includeADBProxy: includeADB) {
                qrPayload = payload
            }
        }
    }

    public func startMirror() {
        Task {
            do {
                try await mirrorService.startMirror()
            } catch {
                status = .error("Mirror failed: \(error)")
            }
        }
    }

    public func startVirtualPhone() {
        Task {
            do {
                try await mirrorService.startView(.virtualPhone)
            } catch {
                status = .error("Virtual Phone failed: \(error)")
            }
        }
    }

    public func startDesktop() {
        Task {
            do {
                try await mirrorService.startDesktop()
            } catch {
                status = .error("Mobile Desktop failed: \(error)")
            }
        }
    }

    public func switchView(_ mode: MirrorViewMode) {
        Task {
            do {
                try await mirrorService.switchView(mode)
            } catch {
                status = .error("Switch view failed: \(error)")
            }
        }
    }

    public func lockPhoneScreen() {
        Task {
            do {
                try await mirrorService.lockPhoneScreen()
            } catch {
                status = .error("Lock screen failed: \(error)")
            }
        }
    }

    public func launchApp(_ app: PhoneApp) {
        Task {
            do {
                try await mirrorService.launchApp(app)
            } catch {
                status = .error("Launch \(app.name) failed: \(error)")
            }
        }
    }

    public func refreshAppList() {
        Task {
            try? await mirrorService.refreshAppList()
        }
    }

    public func stopSession(_ sessionId: Int64) {
        Task {
            await mirrorService.stopSession(sessionId)
        }
    }

    public func setClipboardSync(_ enabled: Bool) {
        clipboardSyncEnabled = enabled
        Task {
            await clipboardService.setEnabled(enabled)
        }
    }

    public func setNotificationsEnabled(_ enabled: Bool) {
        notificationMirrorEnabled = enabled
        Task {
            await notificationService.setEnabled(enabled)
            if enabled && notificationAuthStatus != .authorized {
                requestNotificationAuthorization(forceRequest: true)
            }
        }
    }

    public func refreshNotificationStatus() async {
        notificationAuthStatus = await notificationService.authorizationStatus()
    }

    private func requestNotificationAuthorizationOnStartup() async {
        let current = await notificationService.authorizationStatus()
        notificationAuthStatus = current
        if current == .notDetermined {
            NSApplication.shared.activate()
        }
        let outcome = await notificationService.configureUserNotifications(forceRequest: false)
        notificationAuthStatus = outcome.status
        notificationAuthError = outcome.error
    }

    public func requestNotificationAuthorization(forceRequest: Bool = true) {
        Task {
            let current = await notificationService.authorizationStatus()
            if current == .notDetermined || forceRequest {
                NSApplication.shared.activate()
            }
            let outcome = await notificationService.configureUserNotifications(forceRequest: forceRequest)
            notificationAuthStatus = outcome.status
            notificationAuthError = outcome.error

            if outcome.status == .denied || (forceRequest && outcome.status != .authorized) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    public func sendTestNotification() {
        Task {
            if notificationAuthStatus == .notDetermined {
                NSApplication.shared.activate()
            }
            let result = await notificationService.sendTestNotification()
            notificationAuthStatus = result.status
            notificationAuthError = result.error
            testNotificationSucceeded = result.delivered

            if result.delivered {
                let time = Date().formatted(date: .omitted, time: .standard)
                testNotificationFeedback = "Test notification sent at \(time)."
            } else {
                testNotificationFeedback = result.error ?? "Unable to send test notification."
            }
        }
    }

    /// Reconnects to a paired phone using Wi-Fi `/readyfor/mdns` first, then BLE wake (`0x5246`).
    public func wakePhone(_ phone: PairedPhone) {
        reconnectTask?.cancel()
        reconnectTask = nil
        Task {
            await performWake(phone, showErrors: true)
        }
    }

    public func disconnectPhone() {
        reconnectTask?.cancel()
        reconnectTask = nil
        wakeResetTask?.cancel()
        wakeResetTask = nil
        pendingOpenFinderOnMount = false
        for (_, window) in sessionWindows {
            window.close()
        }
        sessionWindows.removeAll()
        Task {
            await filesService?.unmount()
            await server?.disconnectCurrentSession()
        }
    }

    private func performWake(_ phone: PairedPhone, showErrors: Bool) async {
        guard let server, !status.isConnected else { return }
        wakeResetTask?.cancel()
        status = .waking(phone.deviceName)

        let token = await server.validInviteToken()
        let port = await server.port
        let includeADB = await usbTransport.isADBReady()
        var inviteSent = false

        if let mdns = mdnsDiscovery {
            let discovered = await mdns.endpoint(for: phone.realDeviceId)
            let host = discovered?.host ?? phone.lastMdnsHost
            let mdnsPort = discovered?.port ?? phone.lastMdnsPort
            if let host, let mdnsPort {
                do {
                    try await mdns.sendInvite(to: phone, host: host, port: mdnsPort,
                                              token: token, controlPort: port,
                                              includeADBProxy: includeADB)
                    inviteSent = true
                } catch {
                    // Fall through to BLE wake when the phone app is backgrounded.
                }
            }
        }

        if !inviteSent, !status.isConnected, let ble = bleWake {
            do {
                try await ble.wake(phone: phone, token: token, controlPort: port,
                                   includeADBProxy: includeADB)
                inviteSent = true
            } catch {
                if showErrors {
                    status = .error("Wake failed: \(error)")
                } else if case .waking = status {
                    status = .listening(port: port)
                }
                return
            }
        }

        guard !status.isConnected else { return }
        if !inviteSent {
            if case .waking = status {
                status = .listening(port: port)
            }
            return
        }

        wakeResetTask = Task {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, !status.isConnected else { return }
            if case .waking = status {
                status = .listening(port: port)
            }
        }
    }

    private func scheduleReconnect(for realDeviceId: String) {
        reconnectTask?.cancel()
        reconnectTask = Task {
            for seconds in [3, 10, 30] {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, !status.isConnected else { return }
                guard let phone = pairingStore.phone(realDeviceId: realDeviceId), !phone.userDisconnected else {
                    return
                }
                await performWake(phone, showErrors: false)
            }
        }
    }

    public func forgetPhone(_ phone: PairedPhone) {
        pairingStore.remove(phone.realDeviceId)
        pairedPhones = pairingStore.all
    }

    // MARK: Event streams

    private func observeServerEvents(_ srv: SmartConnectServer) {
        let task = Task {
            for await event in await srv.events() {
                switch event {
                case .listening(let port):
                    if !status.isConnected {
                        status = .listening(port: port)
                    }
                case .connected(let phone, let transport):
                    reconnectTask?.cancel()
                    reconnectTask = nil
                    wakeResetTask?.cancel()
                    wakeResetTask = nil
                    connectionTransport = transport
                    status = .connected(phone)
                    showingQR = false
                    pairedPhones = pairingStore.all
                    if let pending = pendingLaunchApp {
                        pendingLaunchApp = nil
                        Task {
                            try? await Task.sleep(for: .milliseconds(400))
                            launchApp(pending)
                        }
                    }
                case .disconnected(let realDeviceId, _):
                    status = .listening(port: await srv.port)
                    pairedPhones = pairingStore.all
                    if let phone = pairingStore.phone(realDeviceId: realDeviceId), !phone.userDisconnected {
                        scheduleReconnect(for: realDeviceId)
                    }
                case .error(let msg):
                    status = .error(msg)
                }
            }
        }
        eventTasks.append(task)
    }

    private func observeFilesEvents(_ files: PhoneFilesService) {
        let task = Task {
            for await state in await files.events() {
                mountState = state
                if case .mounted(let url, _) = state, pendingOpenFinderOnMount {
                    pendingOpenFinderOnMount = false
                    openFolderInFinder(url)
                } else if case .error = state {
                    pendingOpenFinderOnMount = false
                }
            }
        }
        eventTasks.append(task)
    }

    private func observeUSBTransportEvents() {
        let task = Task {
            for await event in await usbTransport.events() {
                switch event {
                case .adbDeviceConnected:
                    adbUSBConnected = true
                    refreshQR()
                    if !status.isConnected, let first = pairedPhones.first, !first.userDisconnected {
                        wakePhone(first)
                    }
                case .adbDeviceDisconnected:
                    adbUSBConnected = false
                    refreshQR()
                case .networkPathChanged:
                    refreshQR()
                    if !status.isConnected, let first = pairedPhones.first, !first.userDisconnected {
                        wakePhone(first)
                    }
                }
            }
        }
        eventTasks.append(task)
    }

    private func observeProxyNotifications() {
        guard proxyObservers.isEmpty else { return }
        let dnc = DistributedNotificationCenter.default()

        let focusObs = dnc.addObserver(
            forName: Notification.Name("com.smartconnectmac.proxy.focus"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let sidNum = note.userInfo?["sessionId"] as? NSNumber
            let pkg = note.userInfo?["pkg"] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                if let sid = sidNum?.int64Value,
                   self.activeSessions.contains(where: { $0.sessionId == sid })
                {
                    self.focusSession(sid)
                } else if let pkg,
                          let match = self.activeSessions.first(where: { $0.packageName == pkg })
                {
                    self.focusSession(match.sessionId)
                }
            }
        }

        let stopObs = dnc.addObserver(
            forName: Notification.Name("com.smartconnectmac.proxy.stop"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let sidNum = note.userInfo?["sessionId"] as? NSNumber
            let pkg = note.userInfo?["pkg"] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                let targetSid = sidNum?.int64Value
                    ?? pkg.flatMap { p in self.activeSessions.first(where: { $0.packageName == p })?.sessionId }
                if let sid = targetSid {
                    self.sessionWindows.removeValue(forKey: sid)?.close()
                    self.stopSession(sid)
                }
            }
        }

        proxyObservers = [focusObs, stopObs]
    }

    private func observeMirrorEvents() {
        let task = Task {
            for await event in await mirrorService.events() {
                switch event {
                case .sessionStarted(let snap):
                    if let bridge = await mirrorService.bridge(for: snap.sessionId) {
                        sessionBridges[snap.sessionId] = bridge
                    }
                    activeSessions.append(snap)
                    focusedSessionID = snap.sessionId
                    latestOpenedSessionID = snap.sessionId
                    let matchedApp = app(for: snap)
                    let descriptor = PhoneAppDockPinner.descriptor(for: snap, matchedApp: matchedApp)
                    sessionProxyBundleIDs[snap.sessionId] = descriptor.bundleId
                    let rawIcon = matchedApp.flatMap { iconImage(for: $0) }
                    Task {
                        await PhoneAppDockPinner.startOrAttachProxy(
                            for: descriptor,
                            icon: rawIcon,
                            isDesktop: snap.packageName == "desktop",
                            isGenericPhone: snap.packageName == "mirror" || snap.packageName == "mobile",
                            sessionId: snap.sessionId
                        )
                    }
                case .sessionUpdated(let snap):
                    if let idx = activeSessions.firstIndex(where: { $0.sessionId == snap.sessionId }) {
                        activeSessions[idx] = snap
                    }
                case .sessionRaiseRequested(let sid):
                    focusSession(sid)
                case .sessionEnded(let sid, _):
                    activeSessions.removeAll { $0.sessionId == sid }
                    sessionBridges.removeValue(forKey: sid)
                    sessionWindows.removeValue(forKey: sid)?.close()
                    if focusedSessionID == sid {
                        focusedSessionID = activeSessions.last?.sessionId
                    }
                    if let bundleId = sessionProxyBundleIDs.removeValue(forKey: sid),
                       !sessionProxyBundleIDs.values.contains(bundleId)
                    {
                        PhoneAppDockPinner.closeProxy(bundleId: bundleId, sessionId: sid)
                    }
                case .appListUpdated(let apps):
                    installedApps = apps
                    pinnedBundleIDs = PhoneAppDockPinner.pinnedBundleIdentifiers()
                case .iconsUpdated:
                    iconImageCache.removeAll()
                    badgedIconCache.removeAll()
                    iconRevision += 1
                    let pinnedRefresh = installedApps
                        .filter { isPinnedToDock($0) }
                        .map { (PhoneAppDockPinner.descriptor(for: $0), iconImage(for: $0)) }
                    let activeRefresh = activeSessions.compactMap { snap -> (DockProxyDescriptor, NSImage?)? in
                        guard let matchedApp = app(for: snap) else { return nil }
                        return (PhoneAppDockPinner.descriptor(for: snap, matchedApp: matchedApp), iconImage(for: matchedApp))
                    }
                    Task {
                        for (desc, icon) in pinnedRefresh + activeRefresh {
                            await PhoneAppDockPinner.refreshExistingLauncherIcon(for: desc, icon: icon)
                        }
                    }
                case .error(let message):
                    status = .error(message)
                }
            }
        }
        eventTasks.append(task)
    }
}
