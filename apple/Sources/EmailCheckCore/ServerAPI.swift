import Foundation

struct ServerAddress: Codable, Sendable {
    let url: URL
    let token: String

    init(address: String, token: String) throws {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: raw),
            let host = parts.host?.lowercased(), !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            let url = parts.url
        else { throw MailError.invalidAddress }
        let local = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
        guard parts.scheme?.lowercased() == "https" || (parts.scheme?.lowercased() == "http" && local)
        else { throw MailError.invalidAddress }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw MailError.invalidToken
        }
        self.url = url
        self.token = token
    }
}

struct Connection: Codable, Sendable {
    let address: ServerAddress
    let serverId: String
}

enum MailError: LocalizedError, Equatable {
    case invalidAddress, invalidToken, wrongServer, invalidResponse, invalidQuery
    case server(Int, String)
    case missingThread, unavailableFile, busy, offline, pendingWork, pinLimit
    case attachmentLimit, missingUpload

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter the HTTPS server address. HTTP is available on localhost only."
        case .invalidToken: "Enter the token from the server settings."
        case .wrongServer:
            "This database differs from the one you connected to. Check the address before you reconnect."
        case .invalidResponse: "Check the server address and the version of Email Check."
        case .invalidQuery: "Check the search terms, quotes and dates."
        case .attachmentLimit: "Choose up to 100 files with a total size of 25 MiB or less."
        case .missingUpload: "Cannot read an attachment. Remove the file and attach it again."
        case .server(_, let reason): reason
        case .missingThread: "This conversation is no longer available."
        case .unavailableFile: "This attachment is unavailable. Refresh the conversation and try again."
        case .busy: "A sync is in progress. Try again when it finishes."
        case .offline: "Turn off Work Offline to connect to the server."
        case .pendingWork: "Wait for the pending changes to sync, or remove them first."
        case .pinLimit: "You can pin up to \(CacheInfo.extraLimit) conversations. Unpin one to make room."
        }
    }

    var needsAttention: Bool {
        if case .server(let code, _) = self {
            return (400..<500).contains(code) && ![401, 408, 412, 429].contains(code)
        }
        return false
    }
}

struct ListQuery: Encodable, Equatable, Sendable {
    let account: String?
    let view: String
    let filter: String
    let search: String
    var offset = 0
    var limit = 50

    init(account: String?, folder: MailFolder, search: String = "") {
        self.account = account
        self.search = search.trimmingCharacters(in: .whitespacesAndNewlines)
        self.view = self.search.isEmpty ? folder.view : "all"
        self.filter = self.search.isEmpty ? folder.filter : "all"
    }
}

protocol MailService: Sendable, DraftService {
    var serverId: String { get }
    func stateChanges(_ receive: @Sendable (Set<String>) async -> Void) async throws
    func chat(_ request: ChatRequest, receive: @Sendable (ChatEvent) async throws -> Void) async throws
    func manifest(limit: Int, extra: [ThreadID]) async throws -> Manifest
    func threads(_ ids: [ThreadID]) async throws -> [MailThread]
    func list(_ query: ListQuery) async throws -> MailPage
    func searchDomains(account: String?) async throws -> [String]
    func importance(_ request: ImportanceRequest) async throws -> ImportanceRules
    func library() async throws -> Library
    func editOrganizer(_ request: OrganizerRequest) async throws -> OrganizerResult
    func events(start: String, end: String) async throws -> [CalendarEntry]
    func invitation(_ request: InvitationRequest) async throws -> CalendarEntry
    func change(_ change: MailChange) async throws -> MailThread?
    func submit(_ mail: OutgoingMail) async throws -> Delivery
    func delivery(_ ids: [UUID]) async throws -> [Delivery]
    func undo(_ id: UUID) async throws -> Delivery
    func attachment(_ file: FileRequest) async throws -> Data
    func avatar(_ source: AvatarSource) async throws -> Data?
}

extension MailService {
    func avatar(_ source: AvatarSource) async throws -> Data? { nil }
}

// Keep the bearer token and POST bodies on the configured server.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

struct ServerAPI: MailService {
    let connection: Connection
    var serverId: String { connection.serverId }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func connect(_ address: ServerAddress) async throws -> Connection {
        let initial = ServerAPI(connection: Connection(address: address, serverId: ""))
        let result = try await initial.manifest(limit: 1, extra: [])
        guard !result.serverId.isEmpty else { throw MailError.invalidResponse }
        return Connection(address: address, serverId: result.serverId)
    }

    private struct Failure: Decodable { let error: String }

    private func makeRequest<Body: Encodable>(_ operation: String, _ body: Body) throws -> URLRequest {
        let url = connection.address.url.appending(path: "api/v1/" + operation)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + connection.address.token, forHTTPHeaderField: "Authorization")
        if !serverId.isEmpty {
            request.setValue(serverId, forHTTPHeaderField: "X-Email-Check-Server")
        }
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func validate(_ response: URLResponse, type: String, errorBody: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw MailError.invalidResponse }
        if http.statusCode == 412 { throw MailError.wrongServer }
        guard http.statusCode == 200 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: errorBody)
            throw MailError.server(
                http.statusCode,
                failure?.error ?? "Server error \(http.statusCode). Check the address and server settings.")
        }
        guard http.mimeType == type else { throw MailError.invalidResponse }
    }

    private func request<Body: Encodable>(_ operation: String, _ body: Body) async throws -> Data {
        let (bytes, response) = try await Self.session.data(for: makeRequest(operation, body))
        let type = operation == "attachment" ? "application/octet-stream" : "application/json"
        try validate(response, type: type, errorBody: bytes)
        return bytes
    }

    func stream<Body: Encodable>(
        _ operation: String, _ body: Body, type: String,
        receive: @Sendable (String) async throws -> Void
    ) async throws {
        var request = try makeRequest(operation, body)
        request.setValue(type, forHTTPHeaderField: "Accept")
        request.timeoutInterval = 90
        let (bytes, response) = try await Self.session.bytes(for: request)
        let task = bytes.task
        defer { task.cancel() }
        try await withTaskCancellationHandler {
            var failure = Data()
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                for try await byte in bytes.prefix(8192) { failure.append(byte) }
            }
            try validate(response, type: type, errorBody: failure)
            for try await line in bytes.lines {
                try Task.checkCancellation()
                try await receive(line)
            }
        } onCancel: {
            // Stop even if no new bytes arrive.
            task.cancel()
        }
    }

    func stateChanges(_ receive: @Sendable (Set<String>) async -> Void) async throws {
        try await stream("changes", [String: String](), type: "text/event-stream") { line in
            guard line.hasPrefix("data:") else { return }
            let scopes = line.dropFirst(5).split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            await receive(Set(scopes))
        }
    }

    func post<Body: Encodable, Result: Decodable>(_ operation: String, _ body: Body) async throws
        -> Result
    {
        let data = try await request(operation, body)
        do { return try JSONDecoder().decode(Result.self, from: data) } catch {
            throw MailError.invalidResponse
        }
    }

    func setApplePush(token: String, enabled: Bool) async throws {
        struct Input: Encodable {
            let token: String
            let enabled: Bool
        }
        _ = try await request("apple-push", Input(token: token, enabled: enabled))
    }

    func manifest(limit: Int, extra: [ThreadID]) async throws -> Manifest {
        struct Input: Encodable {
            let limit: Int
            let extra: [ThreadID]
        }
        let manifest: Manifest = try await post("manifest", Input(limit: limit, extra: extra))
        guard serverId.isEmpty || serverId == manifest.serverId else { throw MailError.wrongServer }
        return manifest
    }

    func threads(_ ids: [ThreadID]) async throws -> [MailThread] {
        struct Page: Decodable { let threads: [MailThread] }
        let page: Page = try await post("threads", ["ids": ids])
        return page.threads
    }

    func list(_ query: ListQuery) async throws -> MailPage {
        try await post("list", query)
    }

    func searchDomains(account: String?) async throws -> [String] {
        struct Input: Encodable { let account: String? }
        struct Page: Decodable { let domains: [String] }
        let page: Page = try await post("domains", Input(account: account))
        return page.domains
    }

    func library() async throws -> Library {
        try await post("library", [String: String]())
    }

    func editOrganizer(_ request: OrganizerRequest) async throws -> OrganizerResult {
        try await post("organizer", request)
    }

    func events(start: String, end: String) async throws -> [CalendarEntry] {
        struct Page: Decodable { let events: [CalendarEntry] }
        let page: Page = try await post("events", ["start": start, "end": end])
        return page.events
    }

    func invitation(_ request: InvitationRequest) async throws -> CalendarEntry {
        struct Response: Decodable { let event: CalendarEntry }
        let result: Response = try await post("invitation", request)
        return result.event
    }

    func change(_ change: MailChange) async throws -> MailThread? {
        struct Response: Decodable { let thread: MailThread? }
        let result: Response = try await post("change", change)
        return result.thread
    }

    func submit(_ mail: OutgoingMail) async throws -> Delivery {
        // A shared draft must be queued in place, never copied to a new send.
        guard mail.version == nil else { throw MailError.invalidResponse }
        return try await post("submit", mail)
    }

    func delivery(_ ids: [UUID]) async throws -> [Delivery] {
        struct Status: Decodable { let deliveries: [Delivery] }
        let status: Status = try await post("delivery", ["ids": ids])
        return status.deliveries
    }

    func undo(_ id: UUID) async throws -> Delivery {
        try await post("undo", ["id": id])
    }

    func attachment(_ file: FileRequest) async throws -> Data {
        try await request("attachment", file)
    }

    func avatar(_ source: AvatarSource) async throws -> Data? {
        var request = try makeRequest("avatar", source)
        request.timeoutInterval = 25
        let (bytes, response) = try await Self.session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw MailError.invalidResponse }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200, http.mimeType?.hasPrefix("image/") == true else {
            throw MailError.invalidResponse
        }
        let limit = 256 * 1024
        var image = Data()
        for try await byte in bytes.prefix(limit + 1) { image.append(byte) }
        return image.count <= limit ? image : nil
    }
}
