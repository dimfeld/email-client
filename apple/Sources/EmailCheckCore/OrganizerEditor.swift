import Foundation
import Observation

protocol OrganizerItem: Identifiable<Int>, Equatable, Sendable {
    var title: String { get set }
    var categoryId: Int? { get set }
    var createdAt: String? { get }
    var revision: Int? { get }
    var validation: String? { get }
    var delete: OrganizerChange { get }
    func saveImmediately(from original: Self) -> Bool
    func update(from original: Self) -> OrganizerChange
    func mergingEdits(since original: Self, into saved: Self) -> Self
    static func items(in library: Library) -> [Self]
}

extension Note: OrganizerItem {
    var validation: String? { nil }
    var delete: OrganizerChange { .deleteNote(self) }
    func saveImmediately(from original: Note) -> Bool { categoryId != original.categoryId }
    func update(from original: Note) -> OrganizerChange { .updateNote(self) }
    static func items(in library: Library) -> [Note] { library.notes }

    func mergingEdits(since original: Note, into saved: Note) -> Note {
        var result = saved
        if title != original.title { result.title = title }
        if body != original.body { result.body = body }
        if categoryId != original.categoryId { result.categoryId = categoryId }
        return result
    }
}

extension Todo: OrganizerItem {
    var revision: Int? { nil }
    var validation: String? {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a title to save." : nil
    }
    var delete: OrganizerChange { .deleteTodo(self) }
    func saveImmediately(from original: Todo) -> Bool {
        categoryId != original.categoryId || completed != original.completed
            || dueDate != original.dueDate || dueTime != original.dueTime
    }
    func update(from original: Todo) -> OrganizerChange { .updateTodo(original: original, edited: self) }
    static func items(in library: Library) -> [Todo] { library.todos }

    func mergingEdits(since original: Todo, into saved: Todo) -> Todo {
        var result = saved
        if title != original.title { result.title = title }
        if description != original.description { result.description = description }
        if categoryId != original.categoryId { result.categoryId = categoryId }
        if dueDate != original.dueDate { result.dueDate = dueDate }
        if dueTime != original.dueTime || (dueDate != original.dueDate && dueDate == nil) {
            result.dueTime = dueTime
        }
        if completed != original.completed { result.completed = completed }
        return result
    }
}

@MainActor @Observable
final class OrganizerEditor<Item: OrganizerItem> {
    private(set) var original: Item
    private(set) var item: Item
    private(set) var saving = false
    private(set) var replacing = false
    private(set) var conflict = false
    private(set) var issue: String?
    private(set) var removed = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var retry: (id: UUID, sent: Item)?

    // The server trims titles. Keep spaces at the cursor when an autosave
    // finishes between two words, without issuing another save for them.
    private var valueToSave: Item {
        var value = item
        value.title = value.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }
    var dirty: Bool { valueToSave != original }
    var needsAttention: Bool { dirty || conflict || issue != nil }

    init(_ original: Item) {
        self.original = original
        self.item = original
    }

    func edit(_ value: Item, in box: Mailbox) {
        guard !removed, !replacing, value != item else { return }
        let immediate = value.saveImmediately(from: item)
        item = value
        if item.title.contains(where: \.isNewline) {
            item.title = item.title.replacing(/\s*\R\s*/, with: " ")
        }
        timer?.cancel()
        guard !conflict, !saving else { return }
        issue = nil
        guard dirty else { return }
        timer = Task { [weak self] in
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.timer = nil
            await self?.save(in: box)
        }
    }

    // Navigation must not cancel a request that has already reached the server.
    func flush(in box: Mailbox) {
        timer?.cancel()
        timer = nil
        guard dirty, !saving, !conflict, !removed else { return }
        Task { await save(in: box) }
    }

    func receive(_ latest: Item?) {
        guard !saving, !removed else { return }
        guard let latest, latest.createdAt == original.createdAt else {
            if dirty { conflict = true } else { removed = true }
            return
        }
        if dirty && latest.revision != original.revision {
            conflict = true
        } else {
            if valueToSave.title == original.title && latest.title != original.title {
                item.title = latest.title
            }
            item = item.mergingEdits(since: original, into: latest)
            original = latest
            if !dirty {
                conflict = false
                issue = nil
                retry = nil
            }
        }
    }

    func loadLatest(in box: Mailbox) async {
        guard !saving else { return }
        replacing = true
        saving = true
        defer {
            replacing = false
            saving = false
        }
        do {
            try await box.refreshLibrary()
            guard let library = box.state.library,
                let latest = Item.items(in: library).first(where: { $0.id == original.id }),
                latest.createdAt == original.createdAt
            else {
                issue = "This item no longer exists. Copy the text before you leave."
                return
            }
            original = latest
            item = latest
            conflict = false
            retry = nil
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    func save(in box: Mailbox) async {
        guard !removed, dirty, !saving, !conflict, item.validation == nil else { return }
        timer?.cancel()
        timer = nil
        saving = true
        issue = nil
        let sent = valueToSave
        let id = retry.flatMap { $0.sent == sent ? $0.id : nil } ?? UUID()
        retry = (id, sent)
        do {
            try await box.editOrganizer(sent.update(from: original), id: id)
            guard let library = box.state.library,
                let saved = Item.items(in: library).first(where: { $0.id == sent.id }),
                saved.createdAt == sent.createdAt,
                sent.revision.map({ $0 + 1 == saved.revision }) ?? true
            else {
                saving = false
                conflict = true
                return
            }
            retry = nil
            // Keep text entered during the request and the server's new revision.
            item = item.mergingEdits(since: sent, into: saved)
            original = saved
            saving = false
            if dirty { flush(in: box) }
        } catch {
            saving = false
            if case MailError.server(409, _) = error { conflict = true }
            issue = error.localizedDescription
        }
    }

    func delete(in box: Mailbox) async {
        guard !saving, !removed else { return }
        timer?.cancel()
        replacing = true
        saving = true
        defer {
            replacing = false
            saving = false
        }
        do {
            try await box.editOrganizer(original.delete)
            removed = true
        } catch {
            if case MailError.server(409, _) = error { conflict = true }
            issue = error.localizedDescription
        }
    }
}
