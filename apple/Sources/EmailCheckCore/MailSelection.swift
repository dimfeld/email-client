import Foundation

// Keep the message IDs with the displayed summary. A sync can update the thread
// between the first click and the last click of a selection.
struct MessageTargets: Codable, Sendable {
    let all: Set<String>
    let inbox: Set<String>

    init(_ messages: [Message]) {
        all = Set(messages.map(\.id))
        inbox = Set(messages.lazy.filter { $0.labels.contains("INBOX") }.map(\.id))
    }
}

struct SelectedMessages: Sendable {
    let thread: ThreadID
    let messages: Set<String>
}

struct MailSelection {
    private(set) var cursor: ThreadID?
    private var picked: [ThreadID: MessageTargets] = [:]

    var active: Bool { !picked.isEmpty }
    var count: Int { picked.count }
    var ids: Set<ThreadID> { Set(picked.keys) }
    func contains(_ id: ThreadID) -> Bool { picked[id] != nil }

    mutating func clear() { self = MailSelection() }

    mutating func toggle(_ row: ThreadSummary) {
        if picked.removeValue(forKey: row.id) == nil {
            picked[row.id] = row.targets ?? MessageTargets([])
        }
        cursor = active ? row.id : nil
    }

    // A range selection can overlap earlier picks. Keep the earlier message IDs.
    mutating func select(_ ids: Set<ThreadID>, from rows: [ThreadSummary], startingAt start: ThreadID? = nil)
    {
        let previousCursor = cursor ?? start
        cursor = previousCursor
        let old = picked
        picked = [:]
        for row in rows where ids.contains(row.id) {
            picked[row.id] = old[row.id] ?? row.targets ?? MessageTargets([])
            if old[row.id] == nil { cursor = row.id }
        }
        if !active {
            cursor = nil
        } else if picked.count == rows.count {
            // Select All keeps the list at the current conversation.
            cursor = rows.first(where: { $0.id == previousCursor })?.id ?? rows.first?.id
        } else if let cursor, !contains(cursor) {
            self.cursor = rows.first(where: { contains($0.id) })?.id
        }
    }

    mutating func prune(to order: [ThreadID]) {
        guard active else { return }
        let visible = Set(order)
        picked = picked.filter { visible.contains($0.key) }
        if !active {
            cursor = nil
        } else if cursor.map(visible.contains) != true {
            cursor = order.first
        }
    }

    mutating func move(_ step: Int, in order: [ThreadID]) {
        guard let cursor, let index = order.firstIndex(of: cursor) else {
            self.cursor = order.first
            return
        }
        if order.indices.contains(index + step) { self.cursor = order[index + step] }
    }

    func targets(_ action: MailAction, query: ListQuery, visible: [ThreadID]) -> [SelectedMessages] {
        guard action == .delete || (action == .archive && query.view == "inbox") else { return [] }
        return visible.compactMap { id in
            guard query.account == nil || query.account == id.account, let snapshot = picked[id] else {
                return nil
            }
            let messages = action == .archive ? snapshot.inbox : snapshot.all
            return messages.isEmpty ? nil : SelectedMessages(thread: id, messages: messages)
        }
    }
}

struct ChangeGroup: Identifiable, Sendable {
    let id: UUID
    let ids: Set<UUID>
    let count: Int
    let requested: Int
    let action: MailAction
    let deadline: Date

    init?(_ changes: [PendingChange], requested: Int = 1) {
        guard let first = changes.first, let deadline = first.notBefore else { return nil }
        id = first.id
        ids = Set(changes.map(\.id))
        count = Set(changes.map(\.change.thread)).count
        self.requested = requested
        action = first.change.action
        self.deadline = deadline
    }
}
