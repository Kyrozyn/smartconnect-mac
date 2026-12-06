import AppKit
import SmartConnectKit
import SwiftUI

public struct MenuBarView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            Divider()

            if model.showingQR {
                qrPairingSection
                Divider()
            }

            primaryActionsSection

            if !model.activeSessions.isEmpty {
                Divider()
                activeSessionsSection
            }

            if model.status.isConnected {
                Divider()
                togglesSection
                Divider()
                appsSection
            } else {
                if model.notificationMirrorEnabled
                    && (model.notificationAuthStatus == .notDetermined || model.notificationAuthStatus == .denied)
                {
                    Divider()
                    notificationPermissionBanner
                }
                if !model.pairedPhones.isEmpty {
                    Divider()
                    pairedPhonesSection
                }
            }

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 330)
        .fixedSize(horizontal: false, vertical: true)
        .background(MenuBarWindowSizer())
        .task {
            model.startIfNeeded()
            await model.refreshNotificationStatus()
        }
    }

    // MARK: Sections

    private var headerSection: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text("SmartConnectMac")
                    .font(.headline)
                Text(model.status.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if model.status.isConnected {
                Label(model.connectionTransport.rawValue, systemImage: transportIcon)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: .capsule)
            } else if model.adbUSBConnected {
                Label("USB", systemImage: "cable.connector")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: .capsule)
            }
        }
    }

    private var transportIcon: String {
        switch model.connectionTransport {
        case .wifi: "wifi"
        case .directWifi: "personalhotspot"
        case .usb: "cable.connector"
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .connected: .green
        case .listening: .blue
        case .waking, .starting: .orange
        case .error: .red
        }
    }

    private var qrPairingSection: some View {
        VStack(spacing: 8) {
            Text("Scan with Motorola Smart Connect")
                .font(.subheadline.weight(.medium))

            if let qrPayload = model.qrPayload {
                PairingQRView(payload: qrPayload)
                    .frame(width: 210, height: 210)
            } else {
                ProgressView()
                    .frame(width: 210, height: 210)
            }

            HStack {
                Button("Refresh Code") {
                    model.refreshQR()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Hide") {
                    model.showingQR = false
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var primaryActionsSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    model.startVirtualPhone()
                } label: {
                    Label("Virtual Phone", systemImage: "iphone.gen3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.status.isConnected)
                .help("Streams phone on a virtual display while keeping the physical phone screen off")

                Button {
                    if !model.showingQR {
                        model.refreshQR()
                    }
                    model.showingQR.toggle()
                } label: {
                    Label("Pair QR", systemImage: "qrcode")
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 6) {
                Button {
                    model.startDesktop()
                } label: {
                    Label("Desktop", systemImage: "desktopcomputer")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!model.status.isConnected)
                .help("Starts Motorola Mobile Desktop (PC-like desktop mode)")

                Button {
                    model.startMirror()
                } label: {
                    Label("Mirror Screen", systemImage: "rectangle.inset.filled.and.person.filled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!model.status.isConnected)
            }

            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Button {
                        model.openPhoneFilesInFinder()
                    } label: {
                        switch model.mountState {
                        case .mounting:
                            Label("Connecting Finder…", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        case .mounted:
                            Label("Open in Finder", systemImage: "folder.fill")
                                .frame(maxWidth: .infinity)
                        case .error:
                            Label("Retry Finder Mount", systemImage: "folder.badge.questionmark")
                                .frame(maxWidth: .infinity)
                        case .unmounted:
                            Label("Phone Files", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!model.status.isConnected || model.mountState == .mounting)

                    if case .mounted = model.mountState {
                        Button {
                            model.unmountPhoneFiles()
                        } label: {
                            Image(systemName: "eject.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Unmount phone storage from Finder")
                    }
                }

                if case .error(let msg) = model.mountState {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(2)
                }
            }
        }
    }

    private var activeSessionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Active Streams")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(model.activeSessions) { session in
                HStack(spacing: 8) {
                    Button {
                        openWindow(id: "mirror", value: session.sessionId)
                        model.focusSession(session.sessionId)
                    } label: {
                        HStack(spacing: 8) {
                            Image(nsImage: model.dockIcon(for: session))
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 20, height: 20)
                            Text(session.title)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        model.stopSession(session.sessionId)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var togglesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Two-way Clipboard", isOn: Binding(
                get: { model.clipboardSyncEnabled },
                set: { model.setClipboardSync($0) }
            ))
            Toggle("Mirror Notifications", isOn: Binding(
                get: { model.notificationMirrorEnabled },
                set: { model.setNotificationsEnabled($0) }
            ))
            Toggle("Auto-mount Files in Finder", isOn: Binding(
                get: { model.autoMountFilesEnabled },
                set: { model.setAutoMountFiles($0) }
            ))
            if model.notificationMirrorEnabled && model.notificationAuthStatus != .authorized {
                notificationPermissionBanner
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private var notificationPermissionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "bell.badge")
                .foregroundStyle(.orange)
            Text(model.notificationAuthStatus == .denied
                 ? "Notifications disabled in System Settings."
                 : "Allow notifications to mirror phone alerts.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button(model.notificationAuthStatus == .denied ? "Settings" : "Allow") {
                model.requestNotificationAuthorization(forceRequest: true)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
    }

    private var appsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Phone Apps")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    model.refreshAppList()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Refresh app list")
            }

            HStack(spacing: 6) {
                TextField("Filter apps…", text: $model.appSearchQuery)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                if !model.appSearchQuery.isEmpty {
                    Button {
                        model.appSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }

            Group {
                if model.filteredApps.isEmpty {
                    Text(model.installedApps.isEmpty ? "Waiting for phone app list…" : "No matching apps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.vertical, 6)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(model.filteredApps) { app in
                                HStack(spacing: 4) {
                                    Button {
                                        model.launchApp(app)
                                    } label: {
                                        HStack(spacing: 8) {
                                            if let icon = model.iconImage(for: app) {
                                                Image(nsImage: icon)
                                                    .resizable()
                                                    .interpolation(.high)
                                                    .frame(width: 22, height: 22)
                                                    .clipShape(.rect(cornerRadius: 5))
                                            } else {
                                                Image(systemName: "app.badge")
                                                    .frame(width: 22, height: 22)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Text(app.name)
                                                .lineLimit(1)
                                            Spacer()
                                            Image(systemName: "arrow.up.right.square")
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        }
                                        .contentShape(Rectangle())
                                        .padding(.vertical, 3)
                                        .padding(.horizontal, 4)
                                    }
                                    .buttonStyle(.plain)

                                    let pinned = model.isPinnedToDock(app)
                                    Button {
                                        model.togglePinToDock(app)
                                    } label: {
                                        Image(systemName: pinned ? "pin.fill" : "pin")
                                            .font(.caption)
                                            .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
                                            .frame(width: 22, height: 22)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help(pinned ? "Unpin from Dock" : "Pin to Dock")
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(height: 240)
        }
    }

    private var pairedPhonesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Paired Phones")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(model.pairedPhones) { phone in
                HStack {
                    Image(systemName: "iphone")
                        .foregroundStyle(.secondary)
                    Text(phone.deviceName)
                        .lineLimit(1)
                    Spacer()
                    Button("Wake") {
                        model.wakePhone(phone)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button {
                        model.forgetPhone(phone)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var footerSection: some View {
        HStack {
            Button {
                NSApplication.shared.activate()
                openWindow(id: "settings")
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .keyboardShortcut(",")

            Spacer()

            if model.status.isConnected {
                Button("Disconnect") {
                    model.disconnectPhone()
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .help("Disconnect from the current phone")
            }

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}

private struct MenuBarWindowSizer: NSViewRepresentable {
    func makeNSView(context: Context) -> SizerView {
        SizerView()
    }

    func updateNSView(_ nsView: SizerView, context: Context) {
        nsView.scheduleResize()
    }

    @MainActor
    final class SizerView: NSView {
        private var resizeScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleResize()
        }

        override func layout() {
            super.layout()
            scheduleResize()
        }

        func scheduleResize() {
            guard !resizeScheduled else { return }
            resizeScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.resizeScheduled = false
                self.applyWindowSize()
            }
        }

        private func applyWindowSize() {
            guard let window else { return }
            let contentSize = bounds.size
            guard contentSize.width > 10, contentSize.height > 10 else { return }

            let targetRect = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
            let maxHeight = (window.screen?.visibleFrame.height ?? 900) - 24
            let targetHeight = min(targetRect.height, maxHeight)

            let currentFrame = window.frame
            if abs(currentFrame.height - targetHeight) > 1.5 || abs(currentFrame.width - targetRect.width) > 1.5 {
                let newY = currentFrame.maxY - targetHeight
                let newFrame = NSRect(
                    x: currentFrame.origin.x,
                    y: newY,
                    width: targetRect.width,
                    height: targetHeight
                )
                window.setFrame(newFrame, display: true)
            }
        }
    }
}
