#if os(iOS)
    import Observation
    import UIKit
    import UserNotifications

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

        func activate(_ connection: Connection?) {
            self.connection = connection
            if enabled && connection != nil {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }

        func setEnabled(_ value: Bool) async {
            guard !busy else { return }
            busy = true
            issue = nil
            defer { if !awaitingToken { busy = false } }
            do {
                if value {
                    guard try await UNUserNotificationCenter.current()
                        .requestAuthorization(options: [.alert, .sound])
                    else {
                        issue = "Allow notifications for Email Check in iPhone Settings."
                        return
                    }
                    awaitingToken = true
                    UIApplication.shared.registerForRemoteNotifications()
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
            UIApplication.shared.unregisterForRemoteNotifications()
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

    final class ApplePushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
        func application(
            _ application: UIApplication,
            didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
        ) -> Bool {
            UNUserNotificationCenter.current().delegate = self
            return true
        }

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

        func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
            Task { await ApplePush.shared.registered(token) }
        }

        func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
            ApplePush.shared.failed(error)
        }
    }
#endif
