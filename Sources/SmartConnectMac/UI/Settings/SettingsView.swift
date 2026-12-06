import AppKit
import Foundation
import SmartConnectKit
import SwiftUI

public struct SettingsView: View {
    @Bindable var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
        let build = (info?["CFBundleVersion"] as? String) ?? "1"
        return "Version \(short) (\(build))"
    }

    private var notificationStatusLabel: String {
        switch model.notificationAuthStatus {
        case .authorized: "Authorized"
        case .notDetermined: "Not Determined"
        case .denied: "Denied"
        case .unknown: "Unknown"
        }
    }

    private var notificationStatusColor: Color {
        switch model.notificationAuthStatus {
        case .authorized: .green
        case .notDetermined: .orange
        case .denied: .red
        case .unknown: .secondary
        }
    }

    public var body: some View {
        TabView(selection: $model.selectedSettingsTab) {
            aboutTab
                .tag(AppModel.SettingsTab.about)
                .tabItem {
                    Label("About", systemImage: "info.circle")
                }

            testTab
                .tag(AppModel.SettingsTab.test)
                .tabItem {
                    Label("Test", systemImage: "checkmark.seal")
                }
        }
        .frame(minWidth: 440, minHeight: 300)
        .padding(16)
        .task {
            await model.refreshNotificationStatus()
        }
        .onAppear {
            NSApplication.shared.activate()
        }
    }

    // MARK: - Tabs

    private var aboutTab: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: AppIconRenderer.defaultPhoneNSImage(pointSize: 72))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)

                VStack(alignment: .leading, spacing: 4) {
                    Text("SmartConnectMac")
                        .font(.title2.weight(.semibold))
                    Text(appVersion)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Native macOS companion for Motorola Smart Connect: mirroring, virtual phone, desktop mode, notifications, and clipboard.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("Connection")
                        .foregroundStyle(.secondary)
                    Text(model.status.label)
                        .lineLimit(2)
                }
                GridRow {
                    Text("Paired Phones")
                        .foregroundStyle(.secondary)
                    Text("\(model.pairedPhones.count)")
                }
                GridRow {
                    Text("Control Port")
                        .foregroundStyle(.secondary)
                    Text("TCP 52020 (TLS)")
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()
        }
        .padding(8)
    }

    private var testTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Notification Test")
                .font(.headline)

            Text("Send a local test notification to verify macOS banner delivery and permissions for SmartConnectMac.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Circle()
                    .fill(notificationStatusColor)
                    .frame(width: 8, height: 8)
                Text("Permission: \(notificationStatusLabel)")
                    .font(.subheadline)

                Spacer()

                if model.notificationAuthStatus != .authorized {
                    Button(model.notificationAuthStatus == .denied ? "Open Settings" : "Allow") {
                        model.requestNotificationAuthorization(forceRequest: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 8))

            HStack(spacing: 12) {
                Button {
                    model.sendTestNotification()
                } label: {
                    Label("Test Notification", systemImage: "bell.badge")
                }
                .buttonStyle(.borderedProminent)
            }

            if let feedback = model.testNotificationFeedback {
                HStack(spacing: 6) {
                    Image(systemName: model.testNotificationSucceeded == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(model.testNotificationSucceeded == true ? .green : .orange)
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
