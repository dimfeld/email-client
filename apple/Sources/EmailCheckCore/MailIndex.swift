import Foundation

enum MailIndex {
    static let schema = """
        CREATE TABLE IF NOT EXISTS messages (
          id INTEGER PRIMARY KEY, thread TEXT NOT NULL REFERENCES threads(key) ON DELETE CASCADE,
          account TEXT NOT NULL, sender TEXT NOT NULL, recipients TEXT NOT NULL,
          stamp INTEGER NOT NULL, labels TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS byThread ON messages(thread);
        CREATE VIRTUAL TABLE IF NOT EXISTS mail_fts USING fts5(subject, sender, recipients, body, snippet);
        CREATE TRIGGER IF NOT EXISTS remove_message AFTER DELETE ON messages BEGIN
            DELETE FROM mail_fts WHERE rowid = old.id;
        END;
        """

    private static func addressTokens(_ header: String) -> String {
        let separators = CharacterSet(charactersIn: "<>,;\"()").union(.whitespacesAndNewlines)
        var terms: [String] = []
        for address in header.lowercased().components(separatedBy: separators) {
            guard let at = address.lastIndex(of: "@") else { continue }
            terms.append(address)
            var domain = address[address.index(after: at)...]
            while !domain.isEmpty {
                terms.append(String(domain))
                guard let dot = domain.firstIndex(of: ".") else { break }
                domain = domain[domain.index(after: dot)...]
            }
        }
        return " " + terms.joined(separator: " ") + " "
    }

    static func domains(account: String?, in db: Database) throws -> [String] {
        var counts: [String: Int] = [:]
        // Each header contains an address followed by its domain suffixes.
        // Count the full addresses only, so a subdomain does not add a parent.
        let condition = account == nil ? "" : "WHERE account = ?"
        let rows = try db.query(
            "SELECT sender, recipients FROM messages \(condition)",
            account.map { [.text($0)] } ?? []
        ) { ($0.text(0), $0.text(1)) }
        for (sender, recipients) in rows {
            for header in [sender, recipients] {
                for token in header.split(separator: " ") {
                    if let domain = SearchSuggestionSource.domain(of: token) {
                        counts[domain, default: 0] += 1
                    }
                }
            }
        }
        return counts.sorted {
            $0.value == $1.value ? SearchSuggestionSource.earlier($0.key, $1.key) : $0.value > $1.value
        }.map(\.key)
    }

    static func replace(_ thread: MailThread, in db: Database) throws {
        let key = Database.Value.text(thread.id.storageKey)
        try db.run("DELETE FROM messages WHERE thread = ?", [key])
        for message in thread.messages {
            let recipients = message.to + " " + message.cc
            let labels = " " + message.labels.joined(separator: " ") + " "
            try db.run(
                """
                INSERT INTO messages(thread, account, sender, recipients, stamp, labels)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                [
                    key, .text(thread.id.account), .text(addressTokens(message.from)),
                    .text(addressTokens(recipients)), .number(message.sentAt), .text(labels),
                ])
            try db.run(
                """
                INSERT INTO mail_fts(rowid, subject, sender, recipients, body, snippet)
                VALUES (last_insert_rowid(), ?, ?, ?, ?, ?)
                """,
                [
                    .text(message.subject), .text(message.from), .text(recipients),
                    .text(message.body + "\n" + message.quote), .text(message.snippet),
                ])
        }
    }

    private static func tokens(_ text: String) throws -> [String] {
        var inQuote = false
        var result: [String] = []
        var token = ""
        for char in text {
            if char == "\"" {
                inQuote.toggle()
            } else if char.isWhitespace && !inQuote {
                if !token.isEmpty { result.append(token) }
                token = ""
            } else {
                token.append(char)
            }
        }
        if inQuote { throw MailError.invalidQuery }
        if !token.isEmpty { result.append(token) }
        return result
    }

    static func search(_ query: String, account: String?, in db: Database) throws -> [String] {
        var conditions: [String] = []
        var args: [Database.Value] = []
        var terms: [String] = []
        for token in try tokens(query) {
            let pair = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let field = pair.count == 2 ? pair[0].lowercased() : ""
            let value = pair.count == 2 ? pair[1].lowercased() : ""
            if ["from", "to", "before", "after", "in"].contains(field), value.isEmpty {
                throw MailError.invalidQuery
            }
            switch field {
            case "from", "to":
                let column = field == "from" ? "sender" : "recipients"
                conditions.append("instr(m.\(column), ?) > 0")
                args.append(.text(" " + (value.hasPrefix("@") ? String(value.dropFirst()) : value) + " "))
            case "after", "before":
                let strategy = Date.ISO8601FormatStyle().year().month().day()
                guard let date = try? Date(value, strategy: strategy), date.formatted(strategy) == value
                else {
                    throw MailError.invalidQuery
                }
                conditions.append(field == "after" ? "m.stamp >= ?" : "m.stamp < ?")
                args.append(.number(Int64(date.timeIntervalSince1970 * 1000)))
            case "in":
                switch value {
                case "all": conditions.append("1")
                case "archive":
                    conditions.append(
                        "instr(m.labels, ' INBOX ') = 0 AND instr(m.labels, ' SENT ') = 0 AND instr(m.labels, ' DRAFT ') = 0"
                    )
                case "inbox", "starred", "sent", "important":
                    conditions.append("instr(m.labels, ?) > 0")
                    args.append(.text(" " + value.uppercased() + " "))
                default: throw MailError.invalidQuery
                }
            default:
                if token.contains(where: { $0.isLetter || $0.isNumber }) {
                    terms.append("\"\(token)\"")
                }
            }
        }
        if !terms.isEmpty {
            conditions.append("mail_fts MATCH ?")
            args.append(.text(terms.joined(separator: " AND ")))
        }
        if conditions.isEmpty { return [] }
        if let account {
            conditions.append("m.account = ?")
            args.append(.text(account))
        }
        let join = terms.isEmpty ? "" : "JOIN mail_fts ON mail_fts.rowid = m.id"
        let rank = terms.isEmpty ? "" : "bm25(mail_fts),"
        let sql = """
            SELECT m.thread FROM messages m \(join)
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY \(rank) m.stamp DESC, m.id DESC
            """
        var seen: Set<String> = []
        return try db.query(sql, args) { $0.text(0) }.filter { seen.insert($0).inserted }
    }
}
