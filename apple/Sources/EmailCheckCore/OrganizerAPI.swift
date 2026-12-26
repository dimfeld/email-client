import Foundation

struct OrganizerRequest: Encodable, Sendable {
    let id: UUID
    let version: String
    let change: OrganizerChange
}

enum OrganizerChange: Encodable, Sendable {
    case createCategory(String)
    case renameCategory(OrganizerCategory, String)
    case deleteCategory(OrganizerCategory)
    case createNote(title: String = "", body: String = "", categoryId: Int?)
    case updateNote(Note)
    case deleteNote(Note)
    case createTodo(Todo)
    case updateTodo(original: Todo, edited: Todo)
    case deleteTodo(Todo)
    case reorderTodos(categoryId: Int?, ids: [Int])

    private enum Key: CodingKey {
        case action, id, name, previousName, createdAt, revision, title, body, description
        case categoryId, dueDate, dueTime, completed, source, ids
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        func target(_ id: Int, _ createdAt: String?) throws {
            guard let createdAt else { throw MailError.invalidResponse }
            try values.encode(id, forKey: .id)
            try values.encode(createdAt, forKey: .createdAt)
        }
        func noteTarget(_ note: Note) throws {
            try target(note.id, note.createdAt)
            guard let revision = note.revision else { throw MailError.invalidResponse }
            try values.encode(revision, forKey: .revision)
        }
        switch self {
        case .createCategory(let name):
            try values.encode("createCategory", forKey: .action)
            try values.encode(name, forKey: .name)
        case .renameCategory(let category, let name):
            try values.encode("renameCategory", forKey: .action)
            try values.encode(category.id, forKey: .id)
            try values.encode(category.name, forKey: .previousName)
            try values.encode(name, forKey: .name)
        case .deleteCategory(let category):
            try values.encode("deleteCategory", forKey: .action)
            try values.encode(category.id, forKey: .id)
            try values.encode(category.name, forKey: .previousName)
        case .createNote(let title, let body, let categoryId):
            try values.encode("createNote", forKey: .action)
            try values.encode(title, forKey: .title)
            try values.encode(body, forKey: .body)
            try values.encode(categoryId, forKey: .categoryId)
        case .updateNote(let note):
            try values.encode("updateNote", forKey: .action)
            try noteTarget(note)
            try values.encode(note.title, forKey: .title)
            try values.encode(note.body, forKey: .body)
            try values.encode(note.categoryId, forKey: .categoryId)
        case .deleteNote(let note):
            try values.encode("deleteNote", forKey: .action)
            try noteTarget(note)
        case .createTodo(let todo):
            try values.encode("createTodo", forKey: .action)
            try values.encode(todo.title, forKey: .title)
            try values.encode(todo.description, forKey: .description)
            try values.encode(todo.categoryId, forKey: .categoryId)
            try values.encode(todo.dueDate, forKey: .dueDate)
            try values.encode(todo.dueTime, forKey: .dueTime)
            try values.encodeIfPresent(todo.source, forKey: .source)
        case .updateTodo(let original, let edited):
            try values.encode("updateTodo", forKey: .action)
            try target(original.id, original.createdAt)
            // Omission preserves a change in another editor. A JSON null clears a field.
            if original.title != edited.title { try values.encode(edited.title, forKey: .title) }
            if original.description != edited.description {
                try values.encode(edited.description, forKey: .description)
            }
            if original.categoryId != edited.categoryId {
                try values.encode(edited.categoryId, forKey: .categoryId)
            }
            if original.dueDate != edited.dueDate { try values.encode(edited.dueDate, forKey: .dueDate) }
            if original.dueTime != edited.dueTime { try values.encode(edited.dueTime, forKey: .dueTime) }
            if original.completed != edited.completed {
                try values.encode(edited.completed, forKey: .completed)
            }
        case .deleteTodo(let todo):
            try values.encode("deleteTodo", forKey: .action)
            try target(todo.id, todo.createdAt)
        case .reorderTodos(let categoryId, let ids):
            try values.encode("reorderTodos", forKey: .action)
            try values.encode(categoryId, forKey: .categoryId)
            try values.encode(ids, forKey: .ids)
        }
    }
}

struct OrganizerResult: Decodable, Sendable {
    let version: String
    let itemId: Int?
    var library: Library?
    var categories: [OrganizerCategory]?
    var note: Note?
    var todo: Todo?
    var todos: [Todo]?

    func applying(_ request: OrganizerRequest, to current: Library?) throws -> Library {
        if let library, library.version == version { return library }
        guard var result = current, result.version == request.version else {
            throw MailError.invalidResponse
        }
        result.version = version
        switch request.change {
        case .createCategory, .renameCategory:
            guard let categories else { throw MailError.invalidResponse }
            result.categories = categories
        case .deleteCategory:
            // Deleting a category also changes the items that belonged to it.
            throw MailError.invalidResponse
        case .createNote, .updateNote:
            guard let note, note.id == itemId else { throw MailError.invalidResponse }
            result.notes.removeAll { $0.id == note.id }
            result.notes.insert(note, at: 0)
        case .deleteNote(let old):
            result.notes.removeAll { $0.id == old.id }
        case .createTodo, .updateTodo:
            guard let todo, todo.id == itemId else { throw MailError.invalidResponse }
            result.todos.removeAll { $0.id == todo.id }
            result.todos.append(todo)
            result.todos.sort { ($0.position ?? 0, $0.id) < ($1.position ?? 0, $1.id) }
        case .deleteTodo(let old):
            result.todos.removeAll { $0.id == old.id }
        case .reorderTodos:
            guard let todos else { throw MailError.invalidResponse }
            result.todos = todos
        }
        return result
    }
}

enum InvitationResponse: String, CaseIterable, Codable, Sendable {
    case accepted, tentative, declined

    var label: String {
        switch self {
        case .accepted: "Accept"
        case .tentative: "Tentative"
        case .declined: "Decline"
        }
    }
}

enum InvitationAction: Sendable {
    case ignore
    case respond(InvitationResponse)
}

struct InvitationRequest: Encodable, Sendable {
    let account: String
    let calendarId: String
    let eventId: String
    let action: String
    let response: InvitationResponse?
    let confirmed: Bool

    init(event: CalendarEntry, action: InvitationAction) {
        account = event.accountEmail
        calendarId = event.calendarId
        eventId = event.eventId
        switch action {
        case .ignore:
            self.action = "ignore"
            response = nil
            confirmed = false
        case .respond(let status):
            self.action = "respond"
            response = status
            confirmed = true
        }
    }
}
