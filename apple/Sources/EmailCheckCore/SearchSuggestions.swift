import Foundation

struct SearchSuggestion: Equatable, Identifiable, Sendable {
    enum Kind: Sendable { case contact, domain }
    let kind: Kind
    let label: String
    let detail: String
    let field: String
    let query: String

    var id: String { query }
}

// Complete the final word only. A space after an accepted value lets the user
// type another search term without reopening the same suggestions.
private struct SearchCompletion {
    let before: String
    let field: String
    let term: String

    init?(_ query: String) {
        let start =
            query.lastIndex(where: \.isWhitespace).map { query.index(after: $0) }
            ?? query.startIndex
        var word = query[start...].lowercased()[...]
        before = String(query[..<start])
        guard !word.isEmpty, !word.contains("\""), before.filter({ $0 == "\"" }).count.isMultiple(of: 2)
        else { return nil }
        if let split = word.firstIndex(of: ":") {
            field = String(word[..<split])
            guard field == "from" || field == "to" else { return nil }
            word = word[word.index(after: split)...]
        } else {
            field = "from"
        }
        if word.first == "@" { word.removeFirst() }
        guard !word.isEmpty, !word.contains(":") else { return nil }
        term = String(word)
    }

    func replacingWord(with value: String) -> String { "\(before)\(field):\(value) " }
}

// Use the same ordering as the web search field. Prepare the addresses once on
// focus, then filter on the device without making a request for each keystroke.
actor SearchSuggestionSource {
    static let limit = 5
    private struct Entry: Sendable {
        let kind: SearchSuggestion.Kind
        let name: String
        let value: String
        let key: String
        let search: String

        init(_ kind: SearchSuggestion.Kind, _ value: String, name: String = "") {
            self.kind = kind
            self.name = name
            self.value = value
            key = value.lowercased()
            search = name.isEmpty ? key : name.lowercased() + " " + key
        }

        func startsWord(_ term: String) -> Bool {
            search.split { $0.isWhitespace || ".@<>\"'()-".contains($0) }
                .contains { $0.hasPrefix(term) }
        }
    }

    nonisolated let account: String?
    private let entries: [Entry]

    init(contacts: [Contact], account: String?, domains: [String]) {
        self.account = account
        var entries: [Entry] = []
        var extra = Set<String>()
        for contact in contacts where account == nil || contact.accountEmail == account {
            for email in contact.emails where !email.isEmpty {
                let entry = Entry(.contact, email, name: contact.displayName)
                entries.append(entry)
                if let domain = Self.domain(of: entry.key[...]) { extra.insert(domain) }
            }
        }
        // Mail domains are already in frequency order. Domains known only
        // through contacts have zero messages and follow in alphabetical order.
        for domain in domains {
            entries.append(Entry(.domain, domain))
            extra.remove(domain)
        }
        for domain in extra.sorted(by: Self.earlier) {
            entries.append(Entry(.domain, domain))
        }
        self.entries = entries
    }

    static func domain(of email: Substring) -> String? {
        guard let at = email.lastIndex(of: "@"), at != email.startIndex else { return nil }
        let domain = email[email.index(after: at)...]
        return domain.isEmpty ? nil : String(domain)
    }

    static func earlier(_ a: String, _ b: String) -> Bool {
        a.localizedCompare(b) == .orderedAscending
    }

    func suggestions(for query: String) -> [SearchSuggestion] {
        guard let completion = SearchCompletion(query) else { return [] }
        var first: [SearchSuggestion] = []
        var other: [SearchSuggestion] = []
        var seen = Set<String>()
        for entry in entries {
            if Task.isCancelled { return [] }
            guard entry.search.contains(completion.term), seen.insert(entry.key).inserted else { continue }
            let isPrefix = entry.startsWord(completion.term)
            guard isPrefix || other.count < Self.limit else { continue }
            let item = SearchSuggestion(
                kind: entry.kind,
                label: entry.name.isEmpty ? entry.value : entry.name,
                detail: entry.kind == .domain ? "Domain" : entry.name.isEmpty ? "" : entry.value,
                field: completion.field,
                query: completion.replacingWord(with: entry.value))
            if isPrefix {
                first.append(item)
                if first.count == Self.limit { return first }
            } else {
                other.append(item)
            }
        }
        return first + other.prefix(Self.limit - first.count)
    }
}

// A nil selection leaves the user's literal query intact when Return is pressed.
struct SearchSelection: Equatable {
    private(set) var id: String?

    mutating func move(by step: Int, in items: [SearchSuggestion]) {
        guard !items.isEmpty else {
            id = nil
            return
        }
        let current = items.firstIndex { $0.id == id } ?? items.count
        let index = (current + step + items.count + 1) % (items.count + 1)
        id = index < items.count ? items[index].id : nil
    }
}
