import Foundation
import Testing

@testable import EmailCheckCore

private func contact(_ name: String, _ email: String, account: String = primary) -> Contact {
    Contact(
        accountEmail: account, resourceName: email, displayName: name, emails: [email], phones: [],
        organization: nil)
}

private let people = [
    contact("Alice Smith", "alice@example.com"),
    contact("Alice Smith", "ALICE@example.com", account: secondary),
    contact("Malik Jones", "mj@work.org"),
    contact("", "ali@shop.com"),
]
private let source = SearchSuggestionSource(
    contacts: people, account: nil,
    domains: ["example.com", "khalid.net", "alibaba.com"])

@Test func searchSuggestionsMatchWebOrderingAndRemoveDuplicateAddresses() async {
    let suggestions = await source.suggestions(for: "report ali")
    #expect(
        suggestions.map(\.label) == [
            "Alice Smith", "ali@shop.com", "alibaba.com", "Malik Jones", "khalid.net",
        ])
    #expect(suggestions.map(\.detail) == ["alice@example.com", "", "Domain", "mj@work.org", "Domain"])
    #expect(
        suggestions.map(\.query) == [
            "report from:alice@example.com ", "report from:ali@shop.com ", "report from:alibaba.com ",
            "report from:mj@work.org ", "report from:khalid.net ",
        ])
    let many = SearchSuggestionSource(contacts: [], account: nil, domains: (0..<10).map { "site\($0).com" })
    #expect(await many.suggestions(for: "site").count == 5)
    #expect(await source.suggestions(for: "work").map(\.query) == ["from:mj@work.org ", "from:work.org "])
}

@Test func searchSuggestionsPreserveFiltersAndIgnoreQuotedOrFinishedWords() async {
    #expect(
        await source.suggestions(for: "TO:@exam").map(\.query) == [
            "to:alice@example.com ", "to:example.com ",
        ])
    #expect(
        await source.suggestions(for: "\"Blue book\"  in:inbox   FrOm:Sm").first?.query
            == "\"Blue book\"  in:inbox   from:alice@example.com ")
    #expect(await source.suggestions(for: "@ali").first?.label == "Alice Smith")
    #expect(await source.suggestions(for: "to:mj@work").first?.query == "to:mj@work.org ")
    for term in [
        "", "ali ", "from:", "to:@", "in:inb", "after:202", "to:from:ali", "\"ali",
        "\"first ali", "\"ali\"", "from:example.com \n",
    ] {
        #expect(await source.suggestions(for: term).isEmpty)
    }
}

@Test func searchNavigationCyclesThroughTheUnmodifiedQuery() async {
    let matches = await source.suggestions(for: "exam")
    var selection = SearchSelection()
    #expect(selection.id == nil)
    selection.move(by: 1, in: matches)
    #expect(selection.id == matches.first?.id)
    selection.move(by: 1, in: matches)
    #expect(selection.id == matches.last?.id)
    selection.move(by: 1, in: matches)
    #expect(selection.id == nil)
    selection.move(by: -1, in: matches)
    #expect(selection.id == matches.last?.id)
    selection.move(by: -1, in: [])
    #expect(selection.id == nil)
}

@Test func offlineSuggestionsUseOnlyTheCurrentAccountsMailAndContacts() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    let messages = [makeThread(), makeThread("other", account: "alex@studio.net")]
    try await cache.accept(messages, requested: messages.map(\.id))
    try await cache.saveLibrary(
        Library(
            version: "1", start: "", end: "", contacts: people,
            calendars: [], events: [], categories: [], notes: [], todos: []))
    let reopened = try disk.open()
    let all = try await reopened.suggestionSource(account: nil)
    #expect(await all.suggestions(for: "to:stud").first?.query == "to:studio.net ")
    #expect(
        await all.suggestions(for: "org").map(\.label) == [
            "Malik Jones", "news.example.org", "example.org", "work.org",
        ])
    let mine = try await reopened.suggestionSource(account: primary)
    #expect(await mine.suggestions(for: "to:stud").isEmpty)
    #expect(await mine.suggestions(for: "news").map(\.query) == ["from:news.example.org "])
    let other = try await reopened.suggestionSource(account: secondary)
    #expect(await other.suggestions(for: "news").isEmpty)
    #expect(await other.suggestions(for: "work").isEmpty)
    #expect(await other.suggestions(for: "ali").first?.detail == "ALICE@example.com")
    let full = try await reopened.suggestionSource(account: primary, domains: ["remote.net"])
    #expect(await full.suggestions(for: "rem").first?.query == "from:remote.net ")
    #expect(await full.suggestions(for: "work").first?.label == "Malik Jones")
}
