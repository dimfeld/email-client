import Foundation
import Observation

struct ChatItem: Encodable, Equatable, Sendable {
    enum Kind: String, Encodable, Sendable { case note, todo }
    let kind: Kind
    let id: Int
}

enum ChatContext: Equatable, Sendable {
    case email(TodoSource, title: String)
    case item(ChatItem, title: String)

    var title: String {
        switch self {
        case .email(_, let title), .item(_, let title): title
        }
    }
}

struct ChatMessage: Encodable, Equatable, Sendable {
    enum Role: String, Encodable, Sendable { case user, assistant }
    let role: Role
    let content: String
}

struct ChatRequest: Encodable, Sendable {
    let account: String?
    var currentMessage: TodoSource?
    var currentItem: ChatItem?
    var messages: [ChatMessage]
}

struct ChatProgress: Identifiable, Decodable, Sendable {
    let id: String
    let text: String
    let done: Bool
}

struct ChatReference: Decodable, Sendable {
    let id: Int
    let target: TodoSource?
}

struct ChatSource: Identifiable, Decodable, Sendable {
    let id: Int
    let subject: String
    let from: String
    let account: String
}

struct ChatAction: Decodable, Sendable {
    enum Kind: String, Decodable, Sendable { case message, draft, note, todo }
    let kind: Kind
    let label: String
    let itemID: Int?
    let draftID: UUID?

    enum CodingKeys: String, CodingKey { case kind, label, id }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(Kind.self, forKey: .kind)
        label = try values.decode(String.self, forKey: .label)
        itemID = kind == .draft ? nil : try values.decode(Int.self, forKey: .id)
        draftID = kind == .draft ? try values.decode(UUID.self, forKey: .id) : nil
    }
}

struct ChatAnswer: Decodable, Sendable {
    let answer: String
    let sources: [ChatSource]
    let actions: [ChatAction]
    let references: [ChatReference]

    // Ignore URL strings and any unverified bracketed number in the answer.
    func target(_ id: Int, account: String?) -> TodoSource? {
        guard let target = references.first(where: { $0.id == id })?.target,
            account == nil || target.account == account
        else { return nil }
        return target
    }
}

enum ChatEvent: Decodable, Sendable {
    case progress(ChatProgress)
    case text(String)
    case answer(ChatAnswer)
    case error(String)

    private enum Key: String, CodingKey { case type, progress, text, answer, error }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        switch try values.decode(String.self, forKey: .type) {
        case "progress": self = .progress(try values.decode(ChatProgress.self, forKey: .progress))
        case "answer-text": self = .text(try values.decode(String.self, forKey: .text))
        case "answer": self = .answer(try values.decode(ChatAnswer.self, forKey: .answer))
        case "error": self = .error(try values.decode(String.self, forKey: .error))
        default: throw MailError.invalidResponse
        }
    }
}

extension ServerAPI {
    func chat(_ request: ChatRequest, receive: @Sendable (ChatEvent) async throws -> Void) async throws {
        try await stream("chat", request, type: "application/x-ndjson") { line in
            guard !line.isEmpty else { return }
            guard let event = try? JSONDecoder().decode(ChatEvent.self, from: Data(line.utf8)) else {
                throw MailError.invalidResponse
            }
            try await receive(event)
        }
    }
}

struct ChatTurn: Identifiable {
    let id: UUID
    let question: String
    let result: ChatAnswer
    let progress: [ChatProgress]
}

// Keep completed turns in this window's memory only. A partial answer never
// becomes a source link or part of the next request.
@MainActor @Observable
final class EmailChat {
    private(set) var account: String?
    private(set) var context: ChatContext?
    private(set) var turns: [ChatTurn] = []
    private(set) var progress: [ChatProgress] = []
    private(set) var partial = ""
    private(set) var pendingQuestion: String?
    private(set) var issue: String?
    var question = ""
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    var busy: Bool { pendingQuestion != nil }

    func reset(account: String?, context: ChatContext? = nil) {
        stop()
        turns = []
        progress = []
        question = ""
        issue = nil
        self.account = account
        self.context = context
        if case .email(let source, _) = context, let account, source.account != account {
            self.context = nil
        }
    }

    func ask(in box: Mailbox) {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        guard !box.offline else {
            issue = "Connect to the server to use chat."
            return
        }
        var messages = turns.flatMap {
            [
                ChatMessage(role: .user, content: $0.question),
                ChatMessage(role: .assistant, content: $0.result.answer),
            ]
        }
        messages.append(ChatMessage(role: .user, content: text))
        var request = ChatRequest(account: account, messages: messages)
        switch context {
        case .email(let target, _): request.currentMessage = target
        case .item(let item, _): request.currentItem = item
        case nil: break
        }
        let id = UUID()
        requestID = id
        question = ""
        pendingQuestion = text
        issue = nil
        progress = []
        partial = ""
        task = Task { [weak self] in
            do {
                try box.checkActive()
                try await box.service.chat(request) { [weak self] event in
                    try Task.checkCancellation()
                    try await self?.receive(event, request: id, in: box)
                }
                if self?.requestID == id { self?.fail("The chat response ended early.") }
            } catch {
                if self?.requestID == id { self?.fail(error.localizedDescription) }
            }
        }
    }

    func stop() {
        guard busy else { return }
        task?.cancel()
        fail("Chat stopped. Any completed changes still apply.")
    }

    private func fail(_ reason: String) {
        question = pendingQuestion ?? question
        issue = reason
        finish()
    }

    private func finish() {
        task = nil
        requestID = nil
        pendingQuestion = nil
        progress = []
        partial = ""
    }

    private func receive(_ event: ChatEvent, request id: UUID, in box: Mailbox) throws {
        try box.checkActive()
        guard id == requestID, let pendingQuestion else { throw CancellationError() }
        switch event {
        case .progress(let update):
            if let index = progress.firstIndex(where: { $0.id == update.id }) {
                progress[index] = update
            } else {
                progress.append(update)
            }
        case .text(let text):
            partial = text
        case .answer(let result):
            turns.append(ChatTurn(id: id, question: pendingQuestion, result: result, progress: progress))
            finish()
            if !result.actions.isEmpty { Task { await box.refresh() } }
        case .error(let reason):
            fail(reason)
        }
    }
}
