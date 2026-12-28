import Observation
import UserNotifications

#if os(macOS)
    import AppKit
    typealias PushApplication = NSApplication
    typealias PushApplicationDelegate = NSApplicationDelegate
#else
    import UIKit
    typealias PushApplication = UIApplication
    typealias PushApplicationDelegate = UIApplicationDelegate
#endif

@MainActor @Observable
final class ApplePush {
    static let shared = ApplePush()
    private(set) var enabled = UserDefaults.standard.bool(forKey: "mailPushEnabled")
    private(set) var issue: String?
    private(set) var busy = false
    private var token: String? = UserDefaults.standard.string(forKey: "mailPushToken")
    private var connection: Connection?
    struct Destination: Equatable {
        let serverId: String
        let source: TodoSource
    }
    var destination: Destination?
    private var awaitingToken = false

    private var notificationOptions: UNAuthorizationOptions {
        #if os(iOS)
            [.alert, .sound, .badge]
        #else
            [.alert, .sound]
        #endif
    }

    func activate(_ connection: Connection?) async {
        self.connection = connection
        guard enabled, connection != nil else { return }
        #if os(iOS)
            // Existing installations previously asked for alerts and sounds only.
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: notificationOptions)
        #endif
        guard enabled, self.connection != nil else { return }
        PushApplication.shared.registerForRemoteNotifications()
    }

    #if os(iOS)
        func setBadgeCount(_ count: Int) {
            UNUserNotificationCenter.current().setBadgeCount(count, withCompletionHandler: nil)
        }
    #endif

    func setEnabled(_ value: Bool) async {
        guard !busy else { return }
        busy = true
        issue = nil
        defer { if !awaitingToken { busy = false } }
        do {
            if value {
                guard try await UNUserNotificationCenter.current()
                    .requestAuthorization(options: notificationOptions)
                else {
                    issue = "Allow notifications for Email Check in the system notification settings."
                    return
                }
                awaitingToken = true
                PushApplication.shared.registerForRemoteNotifications()
            } else {
                try await disable()
            }
        } catch {
            issue = error.localizedDescription
        }
    }

    func disable() async throws {
        if let token, let connection {
            try await ServerAPI(connection: connection).setApplePush(token: token, enabled: false)
        }
        saveEnabled(false)
        PushApplication.shared.unregisterForRemoteNotifications()
    }

    func registered(_ data: Data) async {
        guard enabled || awaitingToken, let connection else { return }
        let newToken = data.map { String(format: "%02x", $0) }.joined()
        busy = true
        defer {
            awaitingToken = false
            busy = false
        }
        do {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard status != .denied else {
                try await disable()
                return
            }
            if let token, token != newToken {
                try await ServerAPI(connection: connection).setApplePush(token: token, enabled: false)
            }
            try await ServerAPI(connection: connection).setApplePush(token: newToken, enabled: true)
            token = newToken
            UserDefaults.standard.set(newToken, forKey: "mailPushToken")
            saveEnabled(true)
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    func failed(_ error: Error) {
        busy = false
        awaitingToken = false
        issue = error.localizedDescription
    }

    private func saveEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: "mailPushEnabled")
    }
}

final class ApplePushDelegate: NSObject, PushApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let archive = "archive"
    private static let read = "mark-read"
    private static let snooze = "snooze"
    private static let todo = "add-todo"

    private func configureNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: "mail-triage",
                actions: [
                    UNNotificationAction(identifier: Self.archive, title: "Archive"),
                    UNNotificationAction(identifier: Self.read, title: "Mark Read"),
                    UNNotificationAction(identifier: Self.snooze, title: "Snooze 1 Hour"),
                    UNNotificationAction(identifier: Self.todo, title: "Add To-do"),
                ],
                intentIdentifiers: ["INSendMessageIntent"], options: [])
        ])
    }

    #if os(macOS)
        func applicationWillFinishLaunching(_ notification: Notification) {
            configureNotifications()
        }
    #else
        func application(
            _ application: UIApplication,
            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
        ) -> Bool {
            configureNotifications()
            return true
        }
    #endif

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let content = response.notification.request.content
        let info = content.userInfo
        let serverId = info["serverId"] as? String
        let account = info["account"] as? String
        let key = info["key"] as? String
        let message = info["message"] as? String
        let identifier = response.actionIdentifier
        let subject = content.subtitle.isEmpty ? "Follow up on email" : content.subtitle
        let actionIDs = info["actionIds"] as? [String: String]

        Task { @MainActor in
            // UIKit updates the app snapshot when the response completes.
            defer { completionHandler() }
            guard let serverId, let account, let key, let message else { return }
            let source = TodoSource(account: account, key: key, message: message)
            if identifier == UNNotificationDefaultActionIdentifier {
                ApplePush.shared.destination = .init(serverId: serverId, source: source)
                return
            }
            let action: MailAction?
            switch identifier {
            case Self.archive: action = .archive
            case Self.read: action = .markRead
            case Self.snooze: action = .snooze
            case Self.todo: action = nil
            default: return
            }
            let id = actionIDs?[identifier].flatMap(UUID.init(uuidString:)) ?? UUID()
            await Self.queue(action, id: id, source: source, serverId: serverId, subject: subject)
        }
    }

    @MainActor
    private static func queue(
        _ action: MailAction?, id: UUID, source: TodoSource, serverId: String, subject: String
    ) async {
        let session = AppSession.shared
        await session.restore()
        guard let box = session.mailbox, box.state.info.serverId == serverId else { return }
        do {
            if let action {
                let wakeAt = action == .snooze ? Int64(Date.now.addingTimeInterval(3600).timeIntervalSince1970 * 1000) : nil
                let change = MailChange(
                    id: id, thread: source.thread, messages: [source.message], action: action, wakeAt: wakeAt)
                try await box.cache.enqueueNotification(PendingChange(change: change, subject: subject))
            } else {
                let todo = Todo(id: 0, title: subject, source: source)
                try await box.cache.queueNewTodo(PendingNewTodo(id: id, item: todo))
            }
            await box.reload()
            await box.refresh()
        } catch {
            box.alert = error.localizedDescription
        }
    }

    func application(_ application: PushApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Task { await ApplePush.shared.registered(token) }
    }

    func application(_ application: PushApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        ApplePush.shared.failed(error)
    }
}
