import Foundation
import os
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Wire payloads (Services 5 & 37)

public struct PhoneNotificationAction: Decodable, Sendable {
    public let action_id: Int
    public let action_name: String
    public let remote_input: Bool?
}

public struct PhoneNotificationData: Decodable, Sendable {
    public let package_name: String?
    public let apk_name: String?
    public let title: String?
    public let content: String?
    public let big_text: String?
    public let expand_tile: String?
    public let expand_summary: String?
    public let conversation_title: String?
    public let messages: [String]?
    public let message_persons: [String]?
    public let line_text: [String]?
    public let person_name: String?
}

public struct PhoneNotificationEvent: Decodable, Sendable {
    public let version: String?
    public let key: String
    public let event: Int // 0 posted, 1 updated, 2 removed
    public let type: Int  // 0..6 supported, 7 custom view (drop)
    public let actions: [PhoneNotificationAction]?
    public let data: PhoneNotificationData?
}

private struct NotificationCommand<Body: Encodable & Sendable>: Encodable, Sendable {
    let cmd = 0
    let event: Int
    let key: String
    let version = "1.0"
    let data: Body?
}

private struct QuickReplyBody: Encodable, Sendable {
    let reply_content: String
    let smart_reply = false
}

private struct ActionBody: Encodable, Sendable {
    let action_id: Int
}

private struct EmptyBody: Encodable, Sendable {}

// MARK: - Authorization status

public enum NotificationAuthStatus: Sendable, Equatable {
    case unknown
    case notDetermined
    case denied
    case authorized
}

// MARK: - Service implementation

/// Mirrors phone notifications (Services 5 & 37) to `UNUserNotificationCenter` and sends
/// inline quick-replies / action triggers back to the phone (docs/protocol/notifications.md).
public actor NotificationService: ServiceHandler {
    private static let logger = Logger(subsystem: "com.smartconnectmac.app", category: "Notifications")

    public nonisolated let services: Set<ServiceID> = [.notifications, .notificationsOther]

    private struct ShownRecord: Sendable {
        var service: ServiceID
        var summaryHash: Int
        var lastPosted: ContinuousClock.Instant
    }

    private var activeLink: (any PhoneLink)?
    private var enabled = true
    private var shown: [String: ShownRecord] = [:]
    private var delegateBridge: NotificationDelegateBridge?
    private var hasRequestedAuth = false

    public init() {}

    public func setEnabled(_ isEnabled: Bool) {
        enabled = isEnabled
    }

    public func authorizationStatus() async -> NotificationAuthStatus {
        guard Bundle.main.bundleIdentifier != nil else { return .unknown }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized, .provisional, .ephemeral: return .authorized
        @unknown default: return .unknown
        }
    }

    /// Requests notification authorization and installs the response delegate (no-op in non-bundled tests).
    @discardableResult
    public func configureUserNotifications(forceRequest: Bool = false) async
        -> (status: NotificationAuthStatus, error: String?)
    {
        guard Bundle.main.bundleIdentifier != nil else { return (.unknown, nil) }
        if delegateBridge == nil {
            let bridge = await MainActor.run {
                NotificationDelegateBridge(service: self)
            }
            delegateBridge = bridge
        }

        let currentStatus = await authorizationStatus()
        Self.logger.notice("Current notification authorizationStatus=\(String(describing: currentStatus), privacy: .public)")

        guard currentStatus == .notDetermined || (forceRequest && currentStatus != .authorized) else {
            hasRequestedAuth = true
            return (currentStatus, nil)
        }

        let center = UNUserNotificationCenter.current()
        hasRequestedAuth = true
        var errorMessage: String?
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            Self.logger.notice("UNUserNotificationCenter.requestAuthorization granted=\(granted, privacy: .public)")
        } catch {
            let nsErr = error as NSError
            errorMessage = "\(nsErr.domain) (\(nsErr.code)): \(nsErr.localizedDescription)"
            Self.logger.error("UNUserNotificationCenter.requestAuthorization failed: \(errorMessage ?? "", privacy: .public)")
        }

        let updatedStatus = await authorizationStatus()
        Self.logger.notice("Updated notification authorizationStatus=\(String(describing: updatedStatus), privacy: .public)")
        return (updatedStatus, errorMessage)
    }

    public func sendTestNotification() async -> (delivered: Bool, status: NotificationAuthStatus, error: String?) {
        guard Bundle.main.bundleIdentifier != nil else {
            return (false, .unknown, "Test notifications require running from SmartConnectMac.app.")
        }

        let auth = await configureUserNotifications(forceRequest: false)
        guard auth.status == .authorized else {
            return (false, auth.status, auth.error ?? "Notification permission is not granted.")
        }

        let content = UNMutableNotificationContent()
        content.title = "SmartConnectMac"
        content.subtitle = "Test Notification"
        content.body = "Notifications are working on this Mac."
        content.sound = .default
        content.userInfo = ["isTest": true]

        let request = UNNotificationRequest(
            identifier: "smartconnect.test.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            Self.logger.notice("Delivered test notification")
            return (true, .authorized, nil)
        } catch {
            Self.logger.error("Failed to deliver test notification: \(error.localizedDescription, privacy: .public)")
            return (false, .authorized, error.localizedDescription)
        }
    }

    public func linkDidVerify(_ link: any PhoneLink) async {
        activeLink = link
    }

    public func linkDidClose(_ link: any PhoneLink) async {
        guard activeLink?.linkID == link.linkID else { return }
        activeLink = nil
        shown.removeAll()
    }

    public func handle(_ frame: InboundFrame, on link: any PhoneLink) async {
        guard enabled, let event = try? frame.decode(PhoneNotificationEvent.self) else { return }

        // Event 2 = removed; phone sends removals on both 5 and 37 for all keys.
        if event.event == 2 {
            if shown.removeValue(forKey: event.key) != nil, Bundle.main.bundleIdentifier != nil {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [event.key])
            }
            return
        }

        // Drop custom-view notifications (type 7), matching Windows & reference behavior.
        guard event.type != 7, let data = event.data else { return }

        let (title, subtitle, body) = Self.formatText(event: event, data: data)
        guard !title.isEmpty || !body.isEmpty else { return }

        var hasher = Hasher()
        hasher.combine(title)
        hasher.combine(subtitle)
        hasher.combine(body)
        let digest = hasher.finalize()

        let now = ContinuousClock.now
        if let existing = shown[event.key] {
            if existing.summaryHash == digest { return }
            if now - existing.lastPosted < .seconds(1) { return }
        }

        shown[event.key] = ShownRecord(service: frame.service, summaryHash: digest, lastPosted: now)
        if !hasRequestedAuth {
            _ = await configureUserNotifications(forceRequest: false)
        }
        await postBanner(
            key: event.key,
            service: frame.service,
            packageName: data.package_name,
            title: title,
            subtitle: subtitle,
            body: body,
            actions: event.actions ?? []
        )
    }

    // MARK: Outbound commands

    public func sendQuickReply(key: String, text: String, on service: ServiceID? = nil) async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let targetService = service ?? shown[key]?.service ?? .notifications
        let payload = NotificationCommand(event: 0, key: key,
                                          data: QuickReplyBody(reply_content: text))
        try await link.send(targetService, payload)
    }

    public func sendAction(key: String, actionId: Int, on service: ServiceID? = nil) async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let targetService = service ?? shown[key]?.service ?? .notifications
        let payload = NotificationCommand(event: 1, key: key,
                                          data: ActionBody(action_id: actionId))
        try await link.send(targetService, payload)
    }

    public func sendOpen(key: String, on service: ServiceID? = nil) async throws(TransportError) {
        guard let link = activeLink else { throw .notConnected }
        let targetService = service ?? shown[key]?.service ?? .notifications
        let payload: NotificationCommand<EmptyBody> = NotificationCommand(event: 2, key: key, data: nil)
        try await link.send(targetService, payload)
    }

    // MARK: Formatting & Banner delivery

    internal static func formatText(event: PhoneNotificationEvent, data: PhoneNotificationData)
        -> (title: String, subtitle: String, body: String)
    {
        let appName = (data.apk_name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let labeledApp = appName.isEmpty
            ? "Phone"
            : (appName.hasPrefix("Phone - ") ? appName : "Phone - \(appName)")

        let headline = [data.conversation_title, data.title, data.expand_tile]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""

        let body: String
        switch event.type {
        case 3: // messaging
            if let messages = data.messages, !messages.isEmpty {
                let senders = data.message_persons ?? []
                let tail = zip(senders, messages).suffix(4).map { sender, msg in
                    sender.isEmpty ? msg : "\(sender): \(msg)"
                }
                body = tail.isEmpty ? (messages.last ?? "") : tail.joined(separator: "\n")
            } else {
                body = data.content ?? ""
            }
        case 2: // big text
            body = data.big_text ?? data.content ?? ""
        case 4: // inbox
            if let lines = data.line_text, !lines.isEmpty {
                body = lines.prefix(5).joined(separator: "\n")
            } else {
                body = data.expand_summary ?? data.content ?? ""
            }
        default:
            body = data.content ?? data.expand_summary ?? ""
        }

        if headline.isEmpty || headline == appName {
            return (labeledApp, "", body)
        }
        return (headline, labeledApp, body)
    }

    private func postBanner(
        key: String,
        service: ServiceID,
        packageName: String?,
        title: String,
        subtitle: String,
        body: String,
        actions: [PhoneNotificationAction]
    ) async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()

        let categoryId = "smartconnect.notif.\(service.rawValue).\(actions.map { "\($0.action_id)\($0.remote_input == true ? "R" : "")" }.joined(separator: "_"))"
        var unActions: [UNNotificationAction] = []
        for action in actions.prefix(4) {
            if action.remote_input == true {
                unActions.append(UNTextInputNotificationAction(
                    identifier: "REPLY",
                    title: action.action_name.isEmpty ? "Reply" : action.action_name,
                    options: [],
                    textInputButtonTitle: "Send",
                    textInputPlaceholder: "Reply..."
                ))
            } else {
                unActions.append(UNNotificationAction(
                    identifier: "ACTION_\(action.action_id)",
                    title: action.action_name,
                    options: []
                ))
            }
        }

        let category = UNNotificationCategory(
            identifier: categoryId,
            actions: unActions,
            intentIdentifiers: [],
            options: []
        )
        let existing = await center.notificationCategories()
        if !existing.contains(where: { $0.identifier == categoryId }) {
            var updated = existing
            updated.insert(category)
            center.setNotificationCategories(updated)
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.categoryIdentifier = categoryId
        content.userInfo = ["key": key, "service": service.rawValue]
        content.sound = .default

        if let packageName,
           let iconURL = AppIconCache.iconURL(forPackage: packageName),
           let pngData = AppIconRenderer.phoneBadgedPNGData(fromIconURL: iconURL, pixelSize: 256)
        {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("sc-notif-\(UUID().uuidString).png")
            if (try? pngData.write(to: tempURL, options: .atomic)) != nil {
                if let attachment = try? UNNotificationAttachment(
                    identifier: "app-icon",
                    url: tempURL,
                    options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.png.identifier]
                ) {
                    content.attachments = [attachment]
                } else {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }
        }

        let request = UNNotificationRequest(identifier: key, content: content, trigger: nil)
        try? await center.add(request)
    }
}

// MARK: - UNUserNotificationCenterDelegate Bridge

@MainActor
private final class NotificationDelegateBridge: NSObject, UNUserNotificationCenterDelegate {
    private let service: NotificationService

    init(service: NotificationService) {
        self.service = service
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if (userInfo["isTest"] as? Bool) == true {
            completionHandler()
            return
        }
        let key = userInfo["key"] as? String ?? response.notification.request.identifier
        let svcRaw = userInfo["service"] as? Int
        let svc = svcRaw.map(ServiceID.init(rawValue:))
        let actionId = response.actionIdentifier
        let textInput = (response as? UNTextInputNotificationResponse)?.userText
        let service = self.service

        Task {
            if let textInput, actionId == "REPLY" {
                try? await service.sendQuickReply(key: key, text: textInput, on: svc)
            } else if actionId == UNNotificationDefaultActionIdentifier {
                try? await service.sendOpen(key: key, on: svc)
            } else if actionId.hasPrefix("ACTION_"),
                      let id = Int(actionId.dropFirst("ACTION_".count))
            {
                try? await service.sendAction(key: key, actionId: id, on: svc)
            }
        }
        completionHandler()
    }
}
