import SmartConnectKit
import SwiftUI

public struct MirrorWindowView: View {
    public let sessionId: Int64
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    public init(sessionId: Int64, model: AppModel) {
        self.sessionId = sessionId
        self.model = model
    }

    private var session: MirrorSessionSnapshot? {
        model.activeSessions.first { $0.sessionId == sessionId }
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let session {
                MirrorVideoView(
                    sessionId: sessionId,
                    bridge: model.bridge(for: sessionId),
                    streamSize: CGSize(width: session.width, height: session.height),
                    service: model.mirrorService,
                    windowIcon: model.dockIcon(for: session),
                    onWindowFocused: {
                        model.sessionFocused(sessionId)
                    },
                    onWindowAttached: { window in
                        model.registerWindow(window, for: sessionId)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
            } else {
                ContentUnavailableView("Stream Ended", systemImage: "iphone.slash")
                    .frame(minWidth: 360, minHeight: 640)
            }
        }
        .navigationTitle(session?.title ?? "Phone Screen")
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    Task { await model.mirrorService.sendAndroidKey(sessionId: sessionId, key: .back) }
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                }
                .help("Android Back")

                Button {
                    Task { await model.mirrorService.sendAndroidKey(sessionId: sessionId, key: .home) }
                } label: {
                    Label("Home", systemImage: "circle")
                }
                .help("Android Home")

                Button {
                    Task { await model.mirrorService.sendAndroidKey(sessionId: sessionId, key: .appSwitch) }
                } label: {
                    Label("Recents", systemImage: "square.on.square")
                }
                .help("Android Recents")

                if session?.packageName == "mirror" || session?.packageName == "mobile" {
                    Button {
                        let target: MirrorViewMode = session?.packageName == "mirror" ? .virtualPhone : .mirror
                        model.switchView(target)
                    } label: {
                        Label(
                            session?.packageName == "mirror" ? "Virtual Phone" : "Mirror",
                            systemImage: session?.packageName == "mirror" ? "moon.stars" : "iphone.gen3"
                        )
                    }
                    .help("Switch between Mirror and Virtual Phone (physical screen off)")
                }

                Button {
                    model.lockPhoneScreen()
                } label: {
                    Label("Blank Phone", systemImage: "lock.fill")
                }
                .help("Lock / blank physical phone screen while streaming")

                if let session, let app = model.app(for: session) {
                    let pinned = model.isPinnedToDock(app)
                    Button {
                        model.togglePinToDock(app)
                    } label: {
                        Label(pinned ? "Unpin from Dock" : "Pin to Dock", systemImage: pinned ? "pin.fill" : "pin")
                    }
                    .help(pinned ? "Remove phone app shortcut from Dock" : "Pin phone app shortcut to macOS Dock")
                }

                Button(role: .destructive) {
                    model.stopSession(sessionId)
                    dismiss()
                } label: {
                    Label("End Stream", systemImage: "xmark")
                }
            }
        }
        .onDisappear {
            model.stopSession(sessionId)
        }
    }
}
