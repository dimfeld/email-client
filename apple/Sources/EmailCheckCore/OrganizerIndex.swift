import Foundation

struct OrganizerMatches: Equatable, Sendable {
    var notes: [Int] = []
    var todos: [Int] = []
}

// The library already contains every item. Build the same FTS5 indexes as the
// web app in the temporary database so old offline copies are searchable too.
enum OrganizerIndex {
    static let schema = """
        CREATE VIRTUAL TABLE temp.note_search USING fts5(title, body);
        CREATE VIRTUAL TABLE temp.todo_search USING fts5(title, description);
        """

    // Autosaves and calendar updates must not rewrite every indexed document.
    static func update(from previous: Library?, to library: Library?, in db: Database) throws {
        guard let library else {
            try db.run("DELETE FROM note_search")
            try db.run("DELETE FROM todo_search")
            return
        }
        var notes = Dictionary(uniqueKeysWithValues: (previous?.notes ?? []).map { ($0.id, $0) })
        for note in library.notes {
            if let old = notes.removeValue(forKey: note.id), old.title == note.title && old.body == note.body
            {
                continue
            }
            try db.run(
                "INSERT OR REPLACE INTO note_search(rowid, title, body) VALUES(?, ?, ?)",
                [.number(Int64(note.id)), .text(note.title), .text(note.body)])
        }
        for id in notes.keys {
            try db.run("DELETE FROM note_search WHERE rowid = ?", [.number(Int64(id))])
        }
        var todos = Dictionary(uniqueKeysWithValues: (previous?.todos ?? []).map { ($0.id, $0) })
        for todo in library.todos {
            if let old = todos.removeValue(forKey: todo.id),
                old.title == todo.title && old.description == todo.description
            {
                continue
            }
            try db.run(
                "INSERT OR REPLACE INTO todo_search(rowid, title, description) VALUES(?, ?, ?)",
                [.number(Int64(todo.id)), .text(todo.title), .text(todo.description)])
        }
        for id in todos.keys {
            try db.run("DELETE FROM todo_search WHERE rowid = ?", [.number(Int64(id))])
        }
    }

    static func search(_ text: String, in db: Database) throws -> OrganizerMatches {
        var terms: [String] = []
        for token in text.matches(of: /(?:[^\s"]|"[^"]*")+/) {
            let raw = token.output
            if raw.firstMatch(of: /^[a-zA-Z]+:/) != nil { return OrganizerMatches() }
            let phrase = raw.first == "\"" && raw.last == "\""
            let word = raw.filter { $0 != "\"" }
            if word.contains(where: { $0.isLetter || $0.isNumber }) {
                terms.append("\"\(word)\"" + (phrase ? "" : "*"))
            }
        }
        if terms.isEmpty { return OrganizerMatches() }
        let query = Database.Value.text(terms.joined(separator: " AND "))
        return OrganizerMatches(
            notes: try db.query(
                "SELECT rowid FROM note_search WHERE note_search MATCH ? ORDER BY rank", [query]
            ) { Int($0.number(0)) },
            todos: try db.query(
                "SELECT rowid FROM todo_search WHERE todo_search MATCH ? ORDER BY rank", [query]
            ) { Int($0.number(0)) })
    }
}
