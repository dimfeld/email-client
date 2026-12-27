import Foundation

struct Account: Codable, Identifiable, Sendable {
    let email: String
    let displayName: String?
    let alias: String?
    let connected: Bool
    var hasOlder: Bool?
    var contactsSyncedAt: String?

    var id: String { email }
    var name: String { alias ?? displayName ?? email }
}

struct MailCategory: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String
    let level: String
}

// Gmail IDs are scoped to an account, even in the combined inbox.
struct ThreadID: Hashable, Codable, Sendable {
    let account: String
    let key: String

    var storageKey: String { "\(account.utf8.count):\(account)\(key)" }
}

struct ThreadVersion: Codable, Sendable {
    let id: ThreadID
    let version: String
}

struct Manifest: Codable, Sendable {
    let serverId: String
    let libraryVersion: String
    let accounts: [Account]
    let categories: [MailCategory]
    let threads: [ThreadVersion]
    var unreadUsefulCount: Int? = nil
}

struct MailPage: Codable, Sendable {
    let threads: [ThreadVersion]
    let hasMore: Bool
}

struct Attachment: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let filename: String
    let size: Int
    let mimeType: String
    var contentId: String? = nil
}

struct FileRequest: Codable, Hashable, Sendable {
    let account: String
    let message: String
    let id: Int
}

struct ExtractedItem: Codable, Sendable {
    let title: String
    let details: String?
    let dueAt: String?
    let remindAt: String?
}

struct Message: Codable, Identifiable, Sendable {
    let id: String
    let from: String
    let to: String
    var cc = ""
    var replyTo = ""
    var replyCc = ""
    let subject: String
    let sentAt: Int64
    var snippet = ""
    let body: String
    var bodyHtml: String? = nil
    var quote = ""
    var truncated = false
    var labels: Set<String>
    var category: String?
    var importance: String?
    var categoryConfidence: Double?
    var importanceConfidence: Double?
    var hasActionItem: Bool?
    var actionItemProbability: Double?
    var hasReminder: Bool?
    var reminderProbability: Double?
    var classificationFailed = false
    var actionItems: [ExtractedItem] = []
    var reminders: [ExtractedItem] = []
    var attachments: [Attachment] = []

    var date: Date { Date(milliseconds: sentAt) }
    var isSent: Bool { labels.contains("SENT") }
    var sender: String { Self.name(from) }

    static func name(_ address: String) -> String {
        let beforeAddress = address.prefix { $0 != "<" }.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return beforeAddress.isEmpty ? (address.isEmpty ? "Unknown sender" : address) : beforeAddress
    }
}

struct MailThread: Codable, Identifiable, Sendable {
    let id: ThreadID
    let version: String
    var wakeAt: Int64?
    var snoozedMessages: Set<String>?
    var messages: [Message]

    var summary: ThreadSummary? {
        guard let last = messages.last else { return nil }
        let received = messages.filter { !$0.isSent }
        let classified = received.last { $0.category != nil }
        let labels = Set(messages.flatMap(\.labels))
        return ThreadSummary(
            id: id, version: version, subject: last.subject.isEmpty ? "(No subject)" : last.subject,
            from: last.from, to: last.to, date: last.date,
            snippet: last.snippet.isEmpty ? String(last.body.prefix(240)) : last.snippet,
            messageCount: messages.count, labels: labels, hasReceived: !received.isEmpty,
            hasAttachments: messages.contains { !$0.attachments.isEmpty },
            category: classified?.category, categories: Set(received.compactMap(\.category)),
            levels: Set(received.compactMap(\.importance)),
            needsClassification: received.contains { $0.category == nil && $0.labels.contains("INBOX") },
            wakeDate: wakeAt.map(Date.init(milliseconds:)), targets: MessageTargets(messages)
        )
    }
}

struct ThreadSummary: Identifiable, Codable, Sendable {
    let id: ThreadID
    let version: String
    let subject: String
    let from: String
    let to: String
    let date: Date
    let snippet: String
    let messageCount: Int
    let labels: Set<String>
    let hasReceived: Bool?
    let hasAttachments: Bool
    let category: String?
    let categories: Set<String>
    let levels: Set<String>
    let needsClassification: Bool
    let wakeDate: Date?
    let targets: MessageTargets?

    var inbox: Bool { labels.contains("INBOX") }
    var unread: Bool { labels.contains("UNREAD") }
    var starred: Bool { labels.contains("STARRED") }
    var canReturnToInbox: Bool { !inbox && wakeDate == nil && (hasReceived ?? !labels.contains("SENT")) }
    var important: Bool { levels.contains("important") }
    var useful: Bool { important || levels.contains("useful") }
}

enum MailFolder: Hashable, Sendable {
    case inbox, important, useful, pending, starred, sent, snoozed, pinned, all
    case category(String)

    var view: String {
        switch self {
        case .starred: "starred"
        case .sent: "sent"
        case .snoozed: "snoozed"
        case .all, .pinned: "all"
        default: "inbox"
        }
    }

    var filter: String {
        switch self {
        case .important: "important"
        case .useful: "useful"
        case .pending: "pending"
        case .category(let id): id
        default: "all"
        }
    }

    func includes(_ thread: ThreadSummary, pinned: Set<ThreadID>) -> Bool {
        switch self {
        case .inbox: thread.inbox
        case .important: thread.inbox && thread.important
        case .useful: thread.inbox && thread.useful
        case .pending: thread.inbox && thread.needsClassification
        case .starred: thread.starred
        case .sent: thread.labels.contains("SENT")
        case .snoozed: thread.wakeDate != nil
        case .pinned: pinned.contains(thread.id)
        case .all: true
        case .category(let id): thread.inbox && thread.categories.contains(id)
        }
    }

    func ordered(_ a: ThreadSummary, _ b: ThreadSummary) -> Bool {
        if self == .snoozed, let first = a.wakeDate, let second = b.wakeDate, first != second {
            return first < second
        }
        if view == "inbox" && a.starred != b.starred { return a.starred }
        return a.date == b.date ? a.id.storageKey > b.id.storageKey : a.date > b.date
    }
}

struct Library: Codable, Sendable {
    var version: String
    let start: String
    let end: String
    let contacts: [Contact]
    let calendars: [MailCalendar]
    var events: [CalendarEntry]
    var invitations: [CalendarEntry]?
    var categories: [OrganizerCategory]
    var notes: [Note]
    var todos: [Todo]
}

struct Contact: Codable, Identifiable, Sendable {
    let accountEmail: String
    let resourceName: String
    let displayName: String
    let emails: [String]
    let phones: [String]
    let organization: String?

    var id: String { accountEmail + "\0" + resourceName }
    var name: String {
        if !displayName.isEmpty { return displayName }
        if let organization, !organization.isEmpty { return organization }
        return emails.first ?? phones.first ?? "Unnamed contact"
    }
}

struct MailCalendar: Codable, Identifiable, Sendable {
    let accountEmail: String
    let calendarId: String
    let summary: String
    let selected: Bool
    var backgroundColor: String?
    var id: String { accountEmail + "\0" + calendarId }
}

struct CalendarEntry: Codable, Identifiable, Equatable, Sendable {
    let accountEmail: String
    let calendarId: String
    let eventId: String
    let summary: String
    let description: String?
    let location: String?
    let startAt: String
    let endAt: String
    let allDay: Bool
    let organizer: String?
    let attendees: [String]
    let responseStatus: String?
    var status: String?
    var htmlLink: String?
    var meetingLink: String?

    var calendarKey: String { accountEmail + "\0" + calendarId }
    var id: String { calendarKey + "\0" + eventId }

    var start: Date? { allDay ? LocalDay.date(startAt) : Date.timestamp(startAt) }
    var end: Date? { allDay ? LocalDay.date(endAt) : Date.timestamp(endAt) }

    func occurs(on day: Date, calendar: Calendar = LocalDay.calendar) -> Bool {
        guard let event = interval(in: calendar), let interval = calendar.dateInterval(of: .day, for: day) else {
            return false
        }
        return event.start < interval.end && (event.start >= interval.start || event.end > interval.start)
    }
}

struct OrganizerCategory: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
}

struct Note: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    var title: String
    var body: String
    var categoryId: Int?
    let updatedAt: String
    // Older offline copies did not store edit metadata. Refresh them before editing.
    var createdAt: String?
    var revision: Int?
}

struct TodoSource: Codable, Equatable, Sendable {
    let account: String
    let key: String
    let message: String

    var thread: ThreadID { ThreadID(account: account, key: key) }
}

struct Todo: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    var title: String
    var description: String = ""
    var categoryId: Int?
    var dueDate: String?
    var dueTime: String?
    var completedAt: String?
    var position: Int?
    var createdAt: String?
    var source: TodoSource?

    var completed: Bool {
        get { completedAt != nil }
        set { completedAt = newValue ? (completedAt ?? Date.now.ISO8601Format()) : nil }
    }
}

extension Date {
    static func timestamp(_ value: String) -> Date? {
        (try? Date(value, strategy: .iso8601))
            ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    init(milliseconds: Int64) {
        self.init(timeIntervalSince1970: Double(milliseconds) / 1000)
    }
}
