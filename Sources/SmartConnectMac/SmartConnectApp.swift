import AppKit
import SmartConnectKit
import SwiftUI

@MainActor
final class SmartConnectAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedModel: AppModel?

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            Self.sharedModel?.handleIncomingURL(url)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, let sid = Self.sharedModel?.focusedSessionID ?? Self.sharedModel?.activeSessions.last?.sessionId {
            Self.sharedModel?.focusSession(sid)
        }
        sender.activate()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.sharedModel?.terminateAllDockProxies()
    }
}

@main
public struct SmartConnectApp: App {
    @NSApplicationDelegateAdaptor(SmartConnectAppDelegate.self) private var appDelegate
    private let model = AppModel()
    @Environment(\.openWindow) private var openWindow

    public init() {
        SmartConnectAppDelegate.sharedModel = model
    }

    public var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model)
        } label: {
            Image(systemName: model.status.isConnected ? "iphone.radiowaves.left.and.right" : "iphone")
                .task {
                    model.startIfNeeded()
                }
                .onChange(of: model.latestOpenedSessionID) { _, newValue in
                    if let sid = newValue {
                        NSApplication.shared.activate()
                        openWindow(id: "mirror", value: sid)
                    }
                }
        }
        .menuBarExtraStyle(.window)

        WindowGroup("Phone Stream", id: "mirror", for: Int64.self) { $sessionId in
            if let sessionId {
                MirrorWindowView(sessionId: sessionId, model: model)
            } else {
                ContentUnavailableView("No Active Session", systemImage: "iphone.slash")
            }
        }
        .defaultSize(width: 440, height: 840)

        Window("Settings", id: "settings") {
            SettingsView(model: model)
        }
        .defaultSize(width: 460, height: 320)
    }
}
