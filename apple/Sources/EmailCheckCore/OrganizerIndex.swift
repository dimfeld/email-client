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

    static func replace(_ library: Library?, in db: Database) throws {
        try db.run("DELETE FROM note_search")
        try db.run("DELETE FROM todo_search")
        guard let library else { return }
        for note in library.notes {
            try db.run(
                "INSERT INTO note_search(rowid, title, body) VALUES(?, ?, ?)",
                [.number(Int64(note.id)), .text(note.title), .text(note.body)])
        }
        for todo in library.todos {
            try db.run(
                "INSERT INTO todo_search(rowid, title, description) VALUES(?, ?, ?)",
                [.number(Int64(todo.id)), .text(todo.title), .text(todo.description)])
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
