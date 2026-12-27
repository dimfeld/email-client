import SwiftUI

#if os(iOS)
    import AppIntents
    import BackgroundTasks

    enum BackgroundMailRefresh {
        static let identifier = "com.dimfeld.EmailCheck.mail-refresh"

        static func schedule() {
            let request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = Date.now.addingTimeInterval(15 * 60)
            try? BGTaskScheduler.shared.submit(request)
        }

        @MainActor static func run() async {
            let session = AppSession.shared
            await session.restore()
            guard let box = session.mailbox, !box.state.info.workOffline else { return }
            schedule()
            await box.refresh()
        }
    }

    struct NewTodoIntent: AppIntent {
        static let title: LocalizedStringResource = "New To-do"

        @Parameter(title: "Title")
        var name: String

        @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw IntegrationError.emptyTitle }
            let session = AppSession.shared
            await session.restore()
            guard let box = session.mailbox else { throw IntegrationError.noConnection }
            let item = PendingNewTodo(id: UUID(), item: Todo(id: 0, title: String(title.prefix(200))))
            try await box.cache.queueNewTodo(item)
            await box.reload()
            await box.refresh()
            if let pending = box.state.newTodos.first(where: { $0.id == item.id }) {
                if let error = pending.error { return .result(dialog: "To-do needs attention: \(error)") }
                return .result(dialog: "To-do queued for sync.")
            }
            return .result(dialog: "To-do saved.")
        }
    }

    struct ShowImportantMailIntent: AppIntent {
        static let title: LocalizedStringResource = "Show Important Mail"
        static let openAppWhenRun = true

        @MainActor func perform() async throws -> some IntentResult {
            AppSession.shared.route = AppRoute(destination: .important)
            return .result()
        }
    }

    struct EmailCheckShortcuts: AppShortcutsProvider {
        static var appShortcuts: [AppShortcut] {
            AppShortcut(
                intent: NewTodoIntent(),
                phrases: ["Add a to-do in \(.applicationName)"],
                shortTitle: "New To-do", systemImageName: "checklist")
            AppShortcut(
                intent: ShowImportantMailIntent(),
                phrases: ["Show important mail in \(.applicationName)"],
                shortTitle: "Important Mail", systemImageName: "envelope.badge")
        }
    }
#endif

enum IntegrationError: LocalizedError {
    case noConnection, emptyTitle, accessDenied

    var errorDescription: String? {
        switch self {
        case .noConnection: "Connect Email Check to your server first."
        case .emptyTitle: "Enter a title for the to-do."
        case .accessDenied: "Allow access in Settings to save this item."
        }
    }
}

struct AppRoute: Identifiable {
    enum Destination {
        case important
        case compose(MailtoDraft)
        case spotlight(SpotlightTarget)
    }

    let id = UUID()
    let destination: Destination
}

struct MailtoDraft {
    let path: String
    let fields: [URLQueryItem]

    init?(url: URL) {
        guard url.scheme?.lowercased() == "mailto",
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        path = components.path
        fields = components.queryItems ?? []
    }

    func mail(account: String) -> OutgoingMail {
        func values(_ name: String) -> [String] {
            fields.compactMap { $0.name.lowercased() == name ? $0.value : nil }
        }
        func header(_ text: String) -> String {
            text.components(separatedBy: .newlines).joined(separator: " ")
        }
        var mail = OutgoingMail(account: account)
        mail.to = header(([path] + values("to")).filter { !$0.isEmpty }.joined(separator: ", "))
        mail.cc = header(values("cc").joined(separator: ", "))
        mail.bcc = header(values("bcc").joined(separator: ", "))
        mail.subject = header(values("subject").first ?? "")
        mail.text = values("body").first ?? ""
        return mail
    }
}
