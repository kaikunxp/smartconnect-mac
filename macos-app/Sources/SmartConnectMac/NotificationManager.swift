import Foundation
import UserNotifications

/// Bridges phone notifications into native macOS UNUserNotificationCenter with inline Quick Reply
/// and dynamic Android action buttons (e.g. "Mark as read", "Archive", "Delete").
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()
    static let categoryReplyable = "SMARTCONNECT_REPLYABLE"
    static let categoryStandard = "SMARTCONNECT_STANDARD"
    static let actionReply = "REPLY_ACTION"
    static let actionMute = "MUTE_APP_ACTION"
    static let actionPhonePrefix = "PHONE_ACTION_"

    var onReply: ((String, String) -> Void)?
    var onMute: ((String) -> Void)?
    var onAction: ((String, Int, Int) -> Void)?

    private var isAuthorized = false
    private var registeredCategories: [String: UNNotificationCategory] = [:]
    private var deliveredKeys: Set<String> = []

    private func makeReplyAction() -> UNTextInputNotificationAction {
        UNTextInputNotificationAction(
            identifier: Self.actionReply,
            title: "Reply",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Type a reply…"
        )
    }

    private func makeMuteAction() -> UNNotificationAction {
        UNNotificationAction(
            identifier: Self.actionMute,
            title: "Mute App",
            options: []
        )
    }

    func configure() {
        // UNUserNotificationCenter requires a proper .app bundle identifier.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let replyAction = makeReplyAction()
        let muteAction = makeMuteAction()

        let replyCategory = UNNotificationCategory(
            identifier: Self.categoryReplyable,
            actions: [replyAction, muteAction],
            intentIdentifiers: [],
            options: []
        )
        let standardCategory = UNNotificationCategory(
            identifier: Self.categoryStandard,
            actions: [muteAction],
            intentIdentifiers: [],
            options: []
        )
        registeredCategories[Self.categoryReplyable] = replyCategory
        registeredCategories[Self.categoryStandard] = standardCategory
        center.setNotificationCategories(Set(registeredCategories.values))

        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            self.isAuthorized = granted
        }
    }

    private func categoryIdentifier(for event: LocalNotificationEvent) -> (id: String, newlyRegistered: Bool) {
        let phoneActions = Array(event.actions.prefix(3))
        if phoneActions.isEmpty {
            return (event.replyable ? Self.categoryReplyable : Self.categoryStandard, false)
        }
        let sig = "\(event.replyable ? "R" : "S"):" + phoneActions.map { "\($0.id)=\($0.title)" }.joined(separator: "|")
        var hash: UInt64 = 14695981039346656037
        for b in sig.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 1099511628211
        }
        let catId = String(format: "SMARTCONNECT_DYN_%016llx", hash)
        var newlyRegistered = false
        if registeredCategories[catId] == nil {
            var actions: [UNNotificationAction] = []
            if event.replyable {
                actions.append(makeReplyAction())
            }
            for act in phoneActions {
                actions.append(UNNotificationAction(
                    identifier: Self.actionPhonePrefix + act.id,
                    title: act.title,
                    options: []
                ))
            }
            actions.append(makeMuteAction())
            let cat = UNNotificationCategory(
                identifier: catId,
                actions: actions,
                intentIdentifiers: [],
                options: []
            )
            registeredCategories[catId] = cat
            newlyRegistered = true
            // Cap dynamic category cache so it stays lean across long sessions.
            if registeredCategories.count > 48 {
                for key in registeredCategories.keys where key != Self.categoryReplyable && key != Self.categoryStandard && key != catId {
                    registeredCategories.removeValue(forKey: key)
                    if registeredCategories.count <= 32 { break }
                }
            }
            UNUserNotificationCenter.current().setNotificationCategories(Set(registeredCategories.values))
        }
        return (catId, newlyRegistered)
    }

    func post(event: LocalNotificationEvent) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let alreadyDelivered = deliveredKeys.contains(event.key)
        let isSilentUpdate = event.isUpdate || alreadyDelivered
        deliveredKeys.insert(event.key)

        let content = UNMutableNotificationContent()
        content.title = event.title.isEmpty ? event.app : event.title
        if !event.app.isEmpty && event.app != content.title {
            content.subtitle = event.app
        }
        content.body = event.body
        content.sound = isSilentUpdate ? nil : .default
        if isSilentUpdate {
            content.interruptionLevel = .passive
        } else if event.kind == 6 {
            // Incoming call: time-sensitive on initial ring, silent on subsequent timer updates.
            content.interruptionLevel = .timeSensitive
        }
        let cat = categoryIdentifier(for: event)
        content.categoryIdentifier = cat.id
        content.userInfo = [
            "key": event.key,
            "pkg": event.pkg,
            "service": event.service,
            "silent": isSilentUpdate
        ]

        if let iconPath = event.iconPath, FileManager.default.fileExists(atPath: iconPath) {
            let srcURL = URL(fileURLWithPath: iconPath)
            let ext = srcURL.pathExtension.isEmpty ? "png" : srcURL.pathExtension
            let tmpCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("sc-notif-\(UUID().uuidString).\(ext)")
            if (try? FileManager.default.copyItem(at: srcURL, to: tmpCopy)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: "icon", url: tmpCopy, options: nil) {
                content.attachments = [attachment]
            }
        }

        let request = UNNotificationRequest(identifier: event.key, content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        if cat.newlyRegistered {
            // Synchronize with UNUserNotificationCenter so dynamic action buttons appear on the very first banner.
            center.getNotificationCategories { _ in
                center.add(request)
            }
        } else {
            center.add(request)
        }
    }

    func postLocal(summary: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = summary
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "local-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func remove(key: String) {
        deliveredKeys.remove(key)
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [key])
        center.removeDeliveredNotifications(withIdentifiers: [key])
    }

    // Show banners even while Smart Connect is the frontmost app, but keep updates silent.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let isSilent = notification.request.content.userInfo["silent"] as? Bool ?? false
        if isSilent {
            completionHandler([.list])
        } else {
            completionHandler([.banner, .sound, .list])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let key = info["key"] as? String ?? ""
        let pkg = info["pkg"] as? String ?? ""
        let service = info["service"] as? Int ?? 5

        if response.actionIdentifier == Self.actionReply,
           let textResp = response as? UNTextInputNotificationResponse {
            let reply = textResp.userText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty && !key.isEmpty {
                onReply?(key, reply)
            }
        } else if response.actionIdentifier == Self.actionMute, !pkg.isEmpty {
            onMute?(pkg)
        } else if response.actionIdentifier.hasPrefix(Self.actionPhonePrefix),
                  let actionId = Int(response.actionIdentifier.dropFirst(Self.actionPhonePrefix.count)),
                  !key.isEmpty {
            onAction?(key, service, actionId)
        }
        completionHandler()
    }
}
