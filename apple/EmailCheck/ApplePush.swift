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
    #if os(macOS)
        func applicationWillFinishLaunching(_ notification: Notification) {
            UNUserNotificationCenter.current().delegate = self
        }
    #else
        func application(
            _ application: UIApplication,
            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
        ) -> Bool {
            UNUserNotificationCenter.current().delegate = self
            return true
        }
    #endif

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        guard let serverId = info["serverId"] as? String,
              let account = info["account"] as? String,
              let key = info["key"] as? String,
              let message = info["message"] as? String else { return }
        await MainActor.run {
            ApplePush.shared.destination = .init(
                serverId: serverId, source: TodoSource(account: account, key: key, message: message))
        }
    }

    func application(_ application: PushApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Task { await ApplePush.shared.registered(token) }
    }

    func application(_ application: PushApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        ApplePush.shared.failed(error)
    }
}
