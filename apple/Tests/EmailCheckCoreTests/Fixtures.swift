import Foundation

@testable import EmailCheckCore

let primary = "me@example.org"
let secondary = "second@example.org"
let fixtureID = "fixture-server"
let file = Attachment(id: 12, filename: "meeting.pdf", size: 5, mimeType: "application/pdf")

func makeThread(
    _ key: String = "sample", account: String = primary, version: String = "1",
    labels: Set<String> = ["INBOX", "UNREAD"], body: String = "Meet at the library tomorrow."
) -> MailThread {
    let message = Message(
        id: "message-\(key)", from: "Jo <jo@news.example.org>", to: account, replyTo: "jo@example.org",
        replyCc: "other@example.org", subject: "Meeting \(key)", sentAt: 1_767_225_600_000,
        body: body, quote: "Old text", labels: labels, category: "action", importance: "important",
        attachments: key == "sample" ? [file] : []
    )
    return MailThread(id: ThreadID(account: account, key: key), version: version, messages: [message])
}

func makeManifest(_ threads: [MailThread]) -> Manifest {
    Manifest(
        serverId: fixtureID, libraryVersion: "1",
        accounts: [
            Account(email: primary, displayName: "Me", alias: nil, connected: true),
            Account(email: secondary, displayName: nil, alias: nil, connected: true),
        ],
        categories: [
            MailCategory(id: "action", name: "Action needed", description: "", level: "important")
        ], threads: threads.map { ThreadVersion(id: $0.id, version: $0.version) })
}

final class TemporaryCache {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var url: URL { folder.appending(path: "mail.sqlite") }
    func open() throws -> MailCache { try MailCache(url: url, serverId: fixtureID) }
    deinit { try? FileManager.default.removeItem(at: folder) }
}

actor FixtureService: MailService {
    nonisolated let serverId = fixtureID
    var items: [MailThread]
    var offline = false
    var failPage: Int?
    var reject: ThreadID?
    var dropConfirmation = false
    var changes: [MailChange] = []
    var submissions: [UUID] = []
    var fileCalls = 0
    var failFile: Int?
    var pages = 0
    var manifests = 0
    var connections = 0
    var chatRequests: [ChatRequest] = []
    var chatSink: AsyncStream<ChatEvent>.Continuation?
    var eventsSink: AsyncStream<Set<String>>.Continuation?
    var libraryCalls = 0

    init(_ threads: [MailThread]) { items = threads }
    func setThreads(_ threads: [MailThread]) { items = threads }
    func goOffline(_ value: Bool) { offline = value }
    func fail(page: Int?) { failPage = page }
    func interruptDownload(at id: Int?) { failFile = id }
    func rejectChange(to id: ThreadID?) { reject = id }
    func loseResponse() { dropConfirmation = true }
    private func check() throws { if offline { throw URLError(.notConnectedToInternet) } }

    func manifest(limit: Int, extra: [ThreadID]) throws -> Manifest {
        try check()
        manifests += 1
        let recent = Array(items.prefix(limit))
        return makeManifest(recent + items.dropFirst(limit).filter { extra.contains($0.id) })
    }

    func stateChanges(_ receive: @Sendable (Set<String>) async -> Void) async throws {
        try check()
        connections += 1
        let current = connections
        let (events, sink) = AsyncStream<Set<String>>.makeStream()
        eventsSink = sink
        defer { if connections == current { eventsSink = nil } }
        await receive(["all"])
        for await event in events { await receive(event) }
    }

    func notify(_ scopes: Set<String>) { eventsSink?.yield(scopes) }
    func dropStream() { eventsSink?.finish() }

    func chat(_ request: ChatRequest, receive: @Sendable (ChatEvent) async throws -> Void) async throws {
        chatRequests.append(request)
        let (events, sink) = AsyncStream<ChatEvent>.makeStream()
        chatSink = sink
        defer { chatSink = nil }
        for await event in events { try await receive(event) }
    }

    func emit(_ event: ChatEvent) { chatSink?.yield(event) }
    func finishChat() { chatSink?.finish() }

    func threads(_ ids: [ThreadID]) throws -> [MailThread] {
        try check()
        pages += 1
        if pages == failPage { throw URLError(.networkConnectionLost) }
        return items.filter { ids.contains($0.id) }
    }

    func list(_ query: ListQuery) throws -> MailPage {
        try check()
        return MailPage(threads: makeManifest(items).threads, hasMore: false)
    }

    func searchDomains(account: String?) throws -> [String] {
        try check()
        return ["example.org", "news.example.org"]
    }

    func importance(_ request: ImportanceRequest) throws -> ImportanceRules {
        try check()
        throw MailError.invalidResponse
    }

    func library() throws -> Library {
        try check()
        libraryCalls += 1
        return Library(
            version: "1", start: "", end: "", contacts: [], calendars: [], events: [], categories: [],
            notes: [], todos: [])
    }

    func editOrganizer(_ request: OrganizerRequest) throws -> OrganizerResult {
        try check()
        throw MailError.invalidResponse
    }

    func events(start: String, end: String) throws -> [CalendarEntry] {
        try check()
        return []
    }

    func invitation(_ request: InvitationRequest) throws -> CalendarEntry {
        try check()
        throw MailError.invalidResponse
    }

    func change(_ change: MailChange) throws -> MailThread? {
        try check()
        if reject == change.thread { throw MailError.server(409, "Review this thread.") }
        changes.append(change)
        guard let index = items.firstIndex(where: { $0.id == change.thread }) else { return nil }
        let thread = items[index].applying([PendingChange(change: change, subject: "")])
        if thread.messages.isEmpty {
            items.remove(at: index)
            return nil
        }
        let updated = MailThread(
            id: thread.id, version: UUID().uuidString, wakeAt: thread.wakeAt,
            snoozedMessages: thread.snoozedMessages, messages: thread.messages)
        items[index] = updated
        return updated
    }

    func submit(_ mail: OutgoingMail) throws -> Delivery {
        try check()
        submissions.append(mail.id)
        if dropConfirmation {
            dropConfirmation = false
            throw URLError(.networkConnectionLost)
        }
        return Delivery(id: mail.id, status: .queued, sendAt: 5000)
    }

    func delivery(_ ids: [UUID]) throws -> [Delivery] {
        try check()
        return ids.map { Delivery(id: $0, status: .sent, sendAt: nil) }
    }

    func undo(_ id: UUID) throws -> Delivery {
        try check()
        return Delivery(id: id, status: .draft, sendAt: nil)
    }

    func attachment(_ file: FileRequest) throws -> Data {
        try check()
        fileCalls += 1
        if file.id == failFile { throw URLError(.networkConnectionLost) }
        return Data("hello".utf8)
    }

    func drafts(account: String?) throws -> [DraftSummary] { throw MailError.invalidResponse }
    func openDraft(_ id: UUID, account: String?) throws -> SharedDraft { throw MailError.invalidResponse }
    func saveDraft(_ mail: OutgoingMail, requestID: UUID) throws -> SharedDraft { throw MailError.invalidResponse }
    func draftFile(_ file: UUID, draft: UUID, version: Int) throws -> Data { throw MailError.invalidResponse }
    func discardDraft(_ id: UUID, version: Int) throws { throw MailError.invalidResponse }
    func changeDelivery(_ action: DraftAction, id: UUID, version: Int) throws -> Delivery {
        throw MailError.invalidResponse
    }
}
