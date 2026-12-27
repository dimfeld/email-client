import Foundation

enum RuleKind: String, CaseIterable, Codable, Sendable {
    case sender, domain, subject

    var title: String {
        switch self {
        case .sender: "Sender address"
        case .domain: "Sender domain"
        case .subject: "Subject pattern"
        }
    }
}

enum ImportanceLevel: String, CaseIterable, Codable, Sendable {
    case important, useful, other
}

struct ImportanceRule: Identifiable, Codable, Sendable {
    // Only a new rule can omit the server ID.
    var id: Int?
    let kind: RuleKind
    let pattern: String
    let importance: ImportanceLevel
}

struct ImportanceRequest: Encodable, Sendable {
    enum Action: String, Encodable, Sendable { case list, save, remove }
    let account: String
    let source: TodoSource?
    let action: Action
    let rule: ImportanceRule?
}

struct ImportanceRules: Decodable, Sendable {
    struct Suggestions: Decodable, Sendable {
        let sender: String
        let domain: String
        let subject: String
        let importance: ImportanceLevel

        var initialKind: RuleKind { sender.isEmpty ? .subject : .sender }
        func pattern(for kind: RuleKind) -> String {
            switch kind {
            case .sender: sender
            case .domain: domain
            case .subject: subject
            }
        }
    }
    let account: String
    let rules: [ImportanceRule]
    let matched: Int?
    let suggestions: Suggestions?
}

extension ServerAPI {
    func importance(_ request: ImportanceRequest) async throws -> ImportanceRules {
        try await post("importance", request)
    }
}

extension Mailbox {
    func importance(
        _ action: ImportanceRequest.Action, account: String, source: TodoSource? = nil,
        rule: ImportanceRule? = nil
    ) async throws -> ImportanceRules {
        try checkActive()
        if let source, source.account != account { throw MailError.missingThread }
        let result = try await service.importance(
            ImportanceRequest(account: account, source: source, action: action, rule: rule))
        try checkActive()
        let ids = Set(result.rules.compactMap(\.id))
        guard result.account == account, ids.count == result.rules.count,
            result.matched.map(ids.contains) ?? true, (source != nil) == (result.suggestions != nil)
        else { throw MailError.invalidResponse }
        return result
    }
}

extension Message {
    static func probability(_ value: Double?, answer: Bool? = nil) -> String? {
        guard let value, (0...1).contains(value) else { return nil }
        let percent = value.formatted(.percent.precision(.fractionLength(0)))
        guard let answer else { return percent }
        return (answer ? "Yes" : "No") + " (\(percent))"
    }
}
