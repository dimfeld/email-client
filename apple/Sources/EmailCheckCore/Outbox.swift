import Foundation

enum MailAction: String, Codable, Sendable {
    case markRead, markUnread, star, unstar, archive, unarchive, snooze, unsnooze, delete

    var title: String {
        switch self {
        case .markRead: "Mark as Read"
        case .markUnread: "Mark as Unread"
        case .star: "Star"
        case .unstar: "Remove Star"
        case .archive: "Archive"
        case .unarchive: "Move to Inbox"
        case .snooze: "Snooze"
        case .unsnooze: "Cancel Snooze"
        case .delete: "Move to Trash"
        }
    }
}

struct MailChange: Identifiable, Codable, Sendable {
    let id: UUID
    let thread: ThreadID
    let messages: [String]
    let action: MailAction
    let wakeAt: Int64?
}

struct PendingChange: Identifiable, Codable, Sendable {
    let change: MailChange
    let subject: String
    var error: String?
    var notBefore: Date?

    var id: UUID { change.id }
}

extension MailThread {
    // Freeze the Gmail IDs now. A reply that arrives while offline is a different message.
    func change(_ action: MailAction, until: Date? = nil) -> PendingChange? {
        let targets: [Message]
        var time: Int64?
        switch action {
        case .markRead: targets = messages.filter { $0.labels.contains("UNREAD") }
        case .markUnread, .star: targets = Array(messages.suffix(1))
        case .unstar: targets = messages.filter { $0.labels.contains("STARRED") }
        case .archive: targets = messages.filter { $0.labels.contains("INBOX") }
        case .unarchive: targets = Array(messages.filter { !$0.isSent }.suffix(1))
        case .snooze:
            guard let until, until > Date(), wakeAt == nil else { return nil }
            time = Int64(until.timeIntervalSince1970 * 1000)
            targets = messages.filter { $0.labels.contains("INBOX") }
        case .unsnooze:
            guard let wakeAt, let snoozedMessages else { return nil }
            time = wakeAt
            targets = messages.filter { snoozedMessages.contains($0.id) }
        case .delete: targets = messages
        }
        guard let subject = messages.last?.subject, !targets.isEmpty else { return nil }
        let change = MailChange(
            id: UUID(), thread: id, messages: targets.map(\.id), action: action, wakeAt: time)
        return PendingChange(change: change, subject: subject)
    }

    func applying(_ queue: [PendingChange]) -> MailThread {
        var result = self
        for item in queue where item.change.thread == id {
            let ids = Set(item.change.messages)
            if item.change.action == .delete {
                result.messages.removeAll { ids.contains($0.id) }
                continue
            }
            if item.change.action == .snooze {
                result.wakeAt = item.change.wakeAt
                result.snoozedMessages = ids
            } else if item.change.action == .unsnooze {
                result.wakeAt = nil
                result.snoozedMessages = nil
            }
            for index in result.messages.indices where ids.contains(result.messages[index].id) {
                switch item.change.action {
                case .markRead: result.messages[index].labels.remove("UNREAD")
                case .markUnread: result.messages[index].labels.insert("UNREAD")
                case .star: result.messages[index].labels.insert("STARRED")
                case .unstar: result.messages[index].labels.remove("STARRED")
                case .archive, .snooze: result.messages[index].labels.remove("INBOX")
                case .unarchive, .unsnooze: result.messages[index].labels.insert("INBOX")
                case .delete: break
                }
            }
        }
        return result
    }
}

enum ComposeMode: String, Codable, Sendable {
    case new, reply, replyAll, forward
}

struct OutgoingFile: Identifiable, Codable, Equatable, Sendable {
    static let byteLimit = 25 * 1024 * 1024
    static let countLimit = 100

    let id: UUID
    let filename: String
    let mimeType: String
    let size: Int
    // Only populated during import and submission. The offline copy lives in draft_files.
    var data: Data?
    // Server files stay attached by ID even if the user never downloads them.
    var onServer: Bool?

    init(filename: String, mimeType: String, data: Data) {
        id = UUID()
        self.filename = filename
        self.mimeType = mimeType
        size = data.count
        self.data = data
    }
}

struct OutgoingMail: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var account: String
    let mode: ComposeMode
    let source: String?
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var text = ""
    var html: String?
    var version: Int?
    var files: [OutgoingFile]?

    init(account: String, to: String = "", id: UUID = UUID()) {
        self.id = id
        self.account = account
        mode = .new
        source = nil
        self.to = to
    }

    init(account: String, message: Message, mode: ComposeMode) {
        id = UUID()
        self.account = account
        self.mode = mode
        source = message.id
        if mode == .forward {
            subject =
                message.subject.lowercased().hasPrefix("fwd:") ? message.subject : "Fwd: \(message.subject)"
            text = """


                ---------- Forwarded message ----------
                From: \(message.from)
                Date: \(message.date.formatted())
                Subject: \(message.subject)
                To: \(message.to)

                \(message.body)
                \(message.quote)
                """
        } else {
            to = message.replyTo
            if mode == .replyAll { cc = message.replyCc }
            subject =
                message.subject.lowercased().hasPrefix("re:") ? message.subject : "Re: \(message.subject)"
        }
    }

    var hasRecipient: Bool {
        ![to, cc, bcc].joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isEmpty: Bool {
        !hasRecipient && subject.isEmpty && text.isEmpty && (files ?? []).isEmpty
            && html?.localizedCaseInsensitiveContains("<img") != true
    }
}

enum DeliveryStatus: String, Codable, Sendable {
    // Only the device can set these first three states. Once a submission starts,
    // keep its UUID and contents unchanged until the server confirms the result.
    case editing, waiting, submitting
    case draft, queued, sending, sent, failed, uncertain

    var title: String {
        switch self {
        case .editing: "Draft"
        case .waiting: "Waiting for a connection"
        case .submitting: "Waiting for confirmation"
        case .draft: "Saved on server"
        case .queued: "Queued on server"
        case .sending: "Sending"
        case .sent: "Sent"
        case .failed: "Send failed"
        case .uncertain: "Check Sent mail"
        }
    }
}

struct Delivery: Identifiable, Codable, Sendable {
    let id: UUID
    let status: DeliveryStatus
    let sendAt: Int64?
    var version: Int?
}

struct LocalDraft: Identifiable, Codable, Sendable {
    var mail: OutgoingMail
    var status: DeliveryStatus = .editing
    var sendAt: Int64?
    var error: String?
    var updatedAt = Date()
    // A save and a send are separate operations. Keep both IDs through a
    // restart so a lost response can only replay the same operation.
    var saveID: UUID?
    var queueID: UUID?
    var queuedVersion: Int?

    var id: UUID { mail.id }
    var canEdit: Bool { status == .editing }
    var hasLocalEdits: Bool { canEdit && (mail.version == nil || saveID != nil) }
    var needsSubmission: Bool { status == .waiting || status == .submitting }
    var needsStatus: Bool { [.sending, .queued, .uncertain].contains(status) }
}
