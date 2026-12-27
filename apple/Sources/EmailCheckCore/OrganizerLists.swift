import Foundation

enum OrganizerFilter: Hashable, Sendable {
    case all, scheduled
    case category(Int?)

    var categoryId: Int? {
        if case .category(let id) = self { return id }
        return nil
    }

    func includes(_ id: Int?, scheduled: Bool = false) -> Bool {
        switch self {
        case .all: true
        case .scheduled: scheduled
        case .category(let categoryId): id == categoryId
        }
    }

    func name(_ categories: [OrganizerCategory]) -> String {
        switch self {
        case .all: "All"
        case .scheduled: "Scheduled"
        case .category(let id): categories.first { $0.id == id }?.name ?? "Uncategorized"
        }
    }
}

struct TodoSection: Identifiable {
    let id: OrganizerFilter
    let items: [Todo]
}

struct TodoListData {
    let sections: [TodoSection]
    let completed: [Todo]
    let counts: [OrganizerFilter: Int]

    init(items: [Todo], categories: [OrganizerCategory], filter: OrganizerFilter) {
        let open = items.filter { !$0.completed }
        let groups = Dictionary(grouping: open) { OrganizerFilter.category($0.categoryId) }
        let scheduled = open.filter { $0.dueDate != nil }
        var counts = groups.mapValues(\.count)
        counts[.all] = open.count
        counts[.scheduled] = scheduled.count
        self.counts = counts
        if filter == .scheduled {
            let ordered = scheduled.sorted {
                ($0.dueDate ?? "", $0.dueTime ?? "", $0.position ?? 0)
                    < ($1.dueDate ?? "", $1.dueTime ?? "", $1.position ?? 0)
            }
            sections = ordered.isEmpty ? [] : [TodoSection(id: .scheduled, items: ordered)]
        } else {
            let keys: [OrganizerFilter] = [.category(nil)] + categories.map { .category($0.id) }
            sections = keys.compactMap { key in
                guard filter == .all || key == filter, let members = groups[key] else { return nil }
                return TodoSection(id: key, items: members)
            }
        }
        completed = items.filter {
            $0.completed && filter.includes($0.categoryId, scheduled: $0.dueDate != nil)
        }.sorted { ($0.completedAt ?? "") > ($1.completedAt ?? "") }
    }
}

extension Todo {
    var preview: String { description.markdownPreview }

    static func extracted(_ item: ExtractedItem, source: TodoSource) -> Todo {
        var todo = Todo(id: 0, title: item.title, description: item.details ?? "", source: source)
        if let raw = item.dueAt ?? item.remindAt {
            if LocalDay.date(raw) != nil {
                todo.dueDate = raw
            } else if let value = Date.timestamp(raw) {
                todo.dueDate = LocalDay.key(value)
                todo.dueTime = LocalDay.time(value)
            }
        }
        return todo
    }

    func isOverdue(at now: Date) -> Bool {
        guard let dueDate, !completed else { return false }
        let today = LocalDay.key(now)
        if dueDate != today { return dueDate < today }
        guard let dueTime else { return false }
        return dueTime < LocalDay.time(now)
    }

    func dueLabel(at now: Date) -> String? {
        guard let dueDate, let date = LocalDay.date(dueDate, time: dueTime) else { return nil }
        let calendar = LocalDay.calendar
        let label: String
        if calendar.isDate(date, inSameDayAs: now) {
            label = "Today"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
            calendar.isDate(date, inSameDayAs: tomorrow)
        {
            label = "Tomorrow"
        } else {
            label = date.formatted(date: .abbreviated, time: .omitted)
        }
        if dueTime != nil { return label + ", " + date.formatted(date: .omitted, time: .shortened) }
        return label
    }
}

extension String {
    fileprivate var markdownPreview: String {
        String(prefix(1000))
            .replacing(/!\[[^\]]*\]\([^)]*\)/, with: " ")
            .replacing(/\[([^\]]*)\]\([^)]*\)/, with: { String($0.1) })
            .replacing(/(?m)^\s{0,3}(?:#{1,6}\s+|>\s?|[-*+]\s+(?:\[[ xX]\]\s+)?|\d+[.)]\s+)/, with: "")
            .replacing(/[*_~\x60]+/, with: "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension Note {
    var preview: String { body.markdownPreview }

    var label: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let text = preview
        return text.isEmpty ? "Untitled note" : String(text.prefix(120))
    }
}

struct ContactGroup: Identifiable {
    let id: String
    let contacts: [Contact]

    static func groups(_ contacts: [Contact], account: String?, search: String) -> [ContactGroup] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = contacts.filter { contact in
            if let account, contact.accountEmail != account { return false }
            return term.isEmpty
                || ([contact.name, contact.organization ?? ""] + contact.emails + contact.phones)
                    .contains { $0.localizedStandardContains(term) }
        }
        let grouped = Dictionary(grouping: visible) { contact in
            let label = contact.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: .diacriticInsensitive, locale: .current).uppercased()
            guard let first = label.first, first.isASCII && first.isLetter else { return "#" }
            return String(first)
        }
        return grouped.keys.sorted { a, b in a != "#" && (b == "#" || a < b) }.map { letter in
            ContactGroup(
                id: letter,
                contacts: grouped[letter]!.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                })
        }
    }
}
