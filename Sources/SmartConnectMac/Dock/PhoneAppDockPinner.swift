import AppKit
import CoreFoundation
import Foundation
import SmartConnectKit

public struct DockProxyDescriptor: Sendable, Hashable {
    public let bundleId: String
    public let displayName: String
    public let pkg: String
    public let name: String
    public let userId: Int
    public let cmp: String?

    public init(
        bundleId: String,
        displayName: String,
        pkg: String,
        name: String,
        userId: Int = 0,
        cmp: String? = nil
    ) {
        self.bundleId = bundleId
        self.displayName = displayName
        self.pkg = pkg
        self.name = name
        self.userId = userId
        self.cmp = cmp
    }
}

/// Builds signed `"Phone - <App>"` Dock proxy `.app` bundles, manages live Dock proxy processes, and pins/unpins them.
@MainActor
public enum PhoneAppDockPinner {
    private static let dockDomain = "com.apple.dock" as CFString
    private static let persistentAppsKey = "persistent-apps" as CFString
    private static let launcherPrefix = "com.smartconnectmac.launcher."
    private nonisolated static let lsRegisterPath =
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    private static let attachNotification = Notification.Name("com.smartconnectmac.proxy.attach")
    private static let closeNotification = Notification.Name("com.smartconnectmac.proxy.close")

    public enum PinnerError: Error {
        case helperBinaryMissing
    }

    public static let appsDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        return base.appendingPathComponent("SmartConnect Apps", isDirectory: true)
    }()

    public static func bundleIdentifier(for app: PhoneApp) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        let sanitizedPkg = String(app.pkg.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        let base = launcherPrefix + (sanitizedPkg.isEmpty ? "app" : sanitizedPkg)
        return app.userId != 0 ? "\(base).u\(app.userId)" : base
    }

    public static func dockDisplayName(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped: String
        if trimmed.hasPrefix("Phone - ") {
            stripped = String(trimmed.dropFirst("Phone - ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            stripped = trimmed
        }
        let cleanName = stripped.isEmpty ? "App" : stripped
        return "Phone - \(cleanName)"
    }

    public static func descriptor(for app: PhoneApp) -> DockProxyDescriptor {
        DockProxyDescriptor(
            bundleId: bundleIdentifier(for: app),
            displayName: dockDisplayName(for: app.name),
            pkg: app.pkg,
            name: app.name,
            userId: app.userId,
            cmp: app.cmp
        )
    }

    public static func descriptor(for session: MirrorSessionSnapshot, matchedApp: PhoneApp?) -> DockProxyDescriptor {
        if let matchedApp {
            return descriptor(for: matchedApp)
        }
        switch session.packageName {
        case "mobile":
            return DockProxyDescriptor(
                bundleId: launcherPrefix + "mobile",
                displayName: dockDisplayName(for: "Virtual Phone"),
                pkg: "mobile",
                name: "Virtual Phone"
            )
        case "mirror":
            return DockProxyDescriptor(
                bundleId: launcherPrefix + "mirror",
                displayName: dockDisplayName(for: "Mirror"),
                pkg: "mirror",
                name: "Mirror"
            )
        case "desktop":
            return DockProxyDescriptor(
                bundleId: launcherPrefix + "desktop",
                displayName: dockDisplayName(for: "Desktop"),
                pkg: "desktop",
                name: "Desktop"
            )
        default:
            let fallbackApp = PhoneApp(pkg: session.packageName, name: session.title)
            return descriptor(for: fallbackApp)
        }
    }

    public static func launcherAppURL(for descriptor: DockProxyDescriptor, in directory: URL = appsDirectory) -> URL {
        let trimmed = descriptor.displayName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? descriptor.pkg : trimmed
        let folderName = descriptor.userId != 0 ? "\(baseName) (Work)" : baseName
        return directory.appendingPathComponent("\(folderName).app", isDirectory: true)
    }

    public static func launcherAppURL(for app: PhoneApp, in directory: URL = appsDirectory) -> URL {
        launcherAppURL(for: descriptor(for: app), in: directory)
    }

    public static func helperBinaryURL() -> URL? {
        let fm = FileManager.default
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("SmartConnectDockProxy", isDirectory: false)
        if fm.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        if let sibling = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("SmartConnectDockProxy", isDirectory: false),
           fm.isExecutableFile(atPath: sibling.path)
        {
            return sibling
        }
        return nil
    }

    @discardableResult
    public static func createOrUpdateProxyBundle(
        for descriptor: DockProxyDescriptor,
        icnsData: Data?,
        in directory: URL = appsDirectory
    ) async throws -> URL {
        guard let helperURL = helperBinaryURL() else {
            throw PinnerError.helperBinaryMissing
        }

        let bundleURL = launcherAppURL(for: descriptor, in: directory)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)

        let plist: [String: Any] = [
            "CFBundleName": descriptor.displayName,
            "CFBundleDisplayName": descriptor.displayName,
            "CFBundleIdentifier": descriptor.bundleId,
            "CFBundleExecutable": "SmartConnectDockProxy",
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
            "LSMinimumSystemVersion": "15.0",
            "SmartConnectAppConfig": [
                "pkg": descriptor.pkg,
                "name": descriptor.name,
                "userId": descriptor.userId,
                "cmp": descriptor.cmp ?? "",
            ],
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        let fm = FileManager.default
        try fm.createDirectory(at: macOSURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

        let destExecutable = macOSURL.appendingPathComponent("SmartConnectDockProxy", isDirectory: false)
        if fm.fileExists(atPath: destExecutable.path) {
            try fm.removeItem(at: destExecutable)
        }
        try fm.copyItem(at: helperURL, to: destExecutable)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: destExecutable.path)

        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"), options: .atomic)
        if let icnsData {
            try icnsData.write(to: resourcesURL.appendingPathComponent("AppIcon.icns"), options: .atomic)
        }

        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: bundleURL.path)

        let bundlePath = bundleURL.path
        await Task.detached {
            Self.runProcess(executable: "/usr/bin/codesign", arguments: ["--force", "--sign", "-", bundlePath])
            Self.runProcess(executable: lsRegisterPath, arguments: ["-f", bundlePath])
        }.value

        return bundleURL
    }

    public static func startOrAttachProxy(
        for descriptor: DockProxyDescriptor,
        icon: NSImage?,
        isDesktop: Bool,
        isGenericPhone: Bool,
        sessionId: Int64
    ) async {
        let icnsData: Data?
        if isGenericPhone {
            icnsData = AppIconRenderer.defaultPhoneICNSData()
        } else if isDesktop {
            icnsData = AppIconRenderer.desktopPhoneICNSData()
        } else {
            icnsData = AppIconRenderer.phoneBadgedICNSData(base: AppIconRenderer.cgImage(from: icon))
        }

        guard let bundleURL = try? await createOrUpdateProxyBundle(for: descriptor, icnsData: icnsData) else {
            return
        }

        let running = NSRunningApplication.runningApplications(withBundleIdentifier: descriptor.bundleId)
            .filter { !$0.isTerminated }
        if !running.isEmpty {
            DistributedNotificationCenter.default().postNotificationName(
                attachNotification,
                object: descriptor.bundleId,
                userInfo: [
                    "sessionId": NSNumber(value: sessionId),
                    "hostPid": NSNumber(value: ProcessInfo.processInfo.processIdentifier),
                ],
                deliverImmediately: true
            )
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.arguments = [
            "--managed-by-host", String(ProcessInfo.processInfo.processIdentifier),
            "--session-id", String(sessionId),
        ]
        _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
    }

    public static func closeProxy(bundleId: String, sessionId: Int64) {
        DistributedNotificationCenter.default().postNotificationName(
            closeNotification,
            object: bundleId,
            userInfo: ["sessionId": NSNumber(value: sessionId)],
            deliverImmediately: true
        )

        Task {
            try? await Task.sleep(for: .milliseconds(500))
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) where !app.isTerminated {
                app.terminate()
            }
        }
    }

    public static func terminateAllManagedProxies(bundleIDs: Set<String>) {
        let dnc = DistributedNotificationCenter.default()
        for bundleId in bundleIDs {
            dnc.postNotificationName(closeNotification, object: bundleId, userInfo: nil, deliverImmediately: true)
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) where !app.isTerminated {
                app.terminate()
            }
        }
    }

    public static func pinnedBundleIdentifiers() -> Set<String> {
        let entries = readDockPersistentApps()
        var ids = Set<String>()
        for entry in entries {
            guard let tileData = entry["tile-data"] as? [String: Any] else { continue }
            if let bundleId = tileData["bundle-identifier"] as? String,
               bundleId.hasPrefix(launcherPrefix)
            {
                ids.insert(bundleId)
                continue
            }
            if let fileURL = fileURL(from: tileData),
               let bundleId = bundleIdentifierAtBundleURL(fileURL),
               bundleId.hasPrefix(launcherPrefix)
            {
                ids.insert(bundleId)
            }
        }
        return ids
    }

    public static func isPinned(_ app: PhoneApp) -> Bool {
        pinnedBundleIdentifiers().contains(bundleIdentifier(for: app))
    }

    public static func pinToDock(_ app: PhoneApp, icon: NSImage?) async throws {
        let desc = descriptor(for: app)
        let icnsData = AppIconRenderer.phoneBadgedICNSData(base: AppIconRenderer.cgImage(from: icon))
        let bundleURL = try await createOrUpdateProxyBundle(for: desc, icnsData: icnsData)
        var entries = readDockPersistentApps()
        var staleBundleURLs: [URL] = []

        var replacedExisting = false
        for idx in entries.indices where entryMatches(entries[idx], bundleId: desc.bundleId, bundleURL: bundleURL) {
            if let oldURL = (entries[idx]["tile-data"] as? [String: Any]).flatMap({ fileURL(from: $0) }),
               oldURL.standardizedFileURL.path != bundleURL.standardizedFileURL.path
            {
                staleBundleURLs.append(oldURL)
            }
            entries[idx] = dockTileEntry(for: bundleURL)
            replacedExisting = true
        }

        if !replacedExisting {
            entries.append(dockTileEntry(for: bundleURL))
        }

        saveDockPersistentApps(entries)

        for staleURL in staleBundleURLs where staleURL.deletingLastPathComponent().standardizedFileURL.path == appsDirectory.standardizedFileURL.path {
            try? FileManager.default.removeItem(at: staleURL)
        }

        await Task.detached {
            Self.runProcess(executable: "/usr/bin/killall", arguments: ["Dock"])
        }.value
    }

    public static func unpinFromDock(_ app: PhoneApp) {
        let bundleId = bundleIdentifier(for: app)
        let bundleURL = launcherAppURL(for: app)
        var entries = readDockPersistentApps()
        let originalCount = entries.count
        entries.removeAll { entryMatches($0, bundleId: bundleId, bundleURL: bundleURL) }

        if entries.count != originalCount {
            saveDockPersistentApps(entries)
            Task.detached {
                Self.runProcess(executable: "/usr/bin/killall", arguments: ["Dock"])
            }
        }

        let isRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .contains { !$0.isTerminated }
        if !isRunning {
            try? FileManager.default.removeItem(at: bundleURL)
        }
    }

    public static func refreshExistingLauncherIcon(for descriptor: DockProxyDescriptor, icon: NSImage?) async {
        guard let icon else { return }
        let bundleURL = launcherAppURL(for: descriptor)
        guard FileManager.default.fileExists(atPath: bundleURL.path) else { return }
        let icnsData = AppIconRenderer.phoneBadgedICNSData(base: AppIconRenderer.cgImage(from: icon))
        _ = try? await createOrUpdateProxyBundle(for: descriptor, icnsData: icnsData)
    }

    // MARK: - Private Helpers

    private static func dockTileEntry(for bundleURL: URL) -> [String: Any] {
        [
            "tile-data": [
                "file-data": [
                    "_CFURLString": bundleURL.absoluteString,
                    "_CFURLStringType": 15,
                ],
            ],
        ]
    }

    private static func readDockPersistentApps() -> [[String: Any]] {
        guard let raw = CFPreferencesCopyAppValue(persistentAppsKey, dockDomain) as? [[String: Any]] else {
            return []
        }
        return raw
    }

    private static func saveDockPersistentApps(_ entries: [[String: Any]]) {
        CFPreferencesSetAppValue(persistentAppsKey, entries as CFArray, dockDomain)
        CFPreferencesAppSynchronize(dockDomain)
    }

    private static func fileURL(from tileData: [String: Any]) -> URL? {
        guard let fileData = tileData["file-data"] as? [String: Any],
              let urlString = fileData["_CFURLString"] as? String
        else { return nil }
        return URL(string: urlString)
    }

    private static func bundleIdentifierAtBundleURL(_ url: URL) -> String? {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        return plist["CFBundleIdentifier"] as? String
    }

    private static func entryMatches(_ entry: [String: Any], bundleId: String, bundleURL: URL) -> Bool {
        guard let tileData = entry["tile-data"] as? [String: Any] else { return false }
        if let existingId = tileData["bundle-identifier"] as? String, existingId == bundleId {
            return true
        }
        if let existingURL = fileURL(from: tileData) {
            if existingURL.standardizedFileURL.path == bundleURL.standardizedFileURL.path {
                return true
            }
            if let existingBundleId = bundleIdentifierAtBundleURL(existingURL), existingBundleId == bundleId {
                return true
            }
        }
        return false
    }

    private nonisolated static func runProcess(executable: String, arguments: [String]) {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }
}
