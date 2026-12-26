import Foundation

struct Account: Codable, Identifiable, Sendable {
    let email: String
    let displayName: String?
    let alias: String?
    let connected: Bool
    var hasOlder: Bool?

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
            wakeDate: wakeAt.map(Date.init(milliseconds:))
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
    let version: String
    let start: String
    let end: String
    let contacts: [Contact]
    let calendars: [MailCalendar]
    let events: [CalendarEntry]
    let categories: [OrganizerCategory]
    let notes: [Note]
    let todos: [Todo]
}

struct Contact: Codable, Identifiable, Sendable {
    let accountEmail: String
    let resourceName: String
    let displayName: String
    let emails: [String]
    let phones: [String]
    let organization: String?

    var id: String { accountEmail + "\0" + resourceName }
    var name: String { displayName.isEmpty ? emails.first ?? phones.first ?? "No name" : displayName }
}

struct MailCalendar: Codable, Identifiable, Sendable {
    let accountEmail: String
    let calendarId: String
    let summary: String
    let selected: Bool
    var id: String { accountEmail + "\0" + calendarId }
}

struct CalendarEntry: Codable, Identifiable, Sendable {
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

    var calendarKey: String { accountEmail + "\0" + calendarId }
    var id: String { calendarKey + "\0" + eventId }

    private func time(_ value: String) -> Date? {
        if allDay {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            return calendar.date(from: Self.dateParts(value))
        }
        return (try? Date(value, strategy: .iso8601))
            ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    private static func dateParts(_ text: String) -> DateComponents {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return DateComponents() }
        return DateComponents(year: parts[0], month: parts[1], day: parts[2])
    }

    var start: Date? { time(startAt) }
    var end: Date? { time(endAt) }

    func occurs(on day: Date, calendar: Calendar = .current) -> Bool {
        guard let start, let end, let interval = calendar.dateInterval(of: .day, for: day) else {
            return false
        }
        return start < interval.end && (start >= interval.start || end > interval.start)
    }
}

struct OrganizerCategory: Codable, Identifiable, Sendable {
    let id: Int
    let name: String
}

struct Note: Codable, Identifiable, Sendable {
    let id: Int
    let title: String
    let body: String
    let categoryId: Int?
    let updatedAt: String
}

struct Todo: Codable, Identifiable, Sendable {
    let id: Int
    let title: String
    let description: String
    let categoryId: Int?
    let dueDate: String?
    let dueTime: String?
    let completedAt: String?
}

extension Date {
    init(milliseconds: Int64) {
        self.init(timeIntervalSince1970: Double(milliseconds) / 1000)
    }
}
