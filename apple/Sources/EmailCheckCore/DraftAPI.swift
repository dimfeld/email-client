import Foundation

struct DraftSummary: Decodable, Identifiable, Sendable {
    let id: UUID
    let account: String
    let subject: String
    let to: String
    let status: DeliveryStatus
    let version: Int
    let updatedAt: String
    let sendAt: Int64?
    let fileCount: Int

    var editable: Bool { status == .draft || status == .failed }
}

struct SharedDraft: Decodable, Sendable {
    let mail: OutgoingMail
    let status: DeliveryStatus
    let sendAt: Int64?
}

enum DraftAction: Sendable {
    case queue(UUID)
    case undo, check, recover
}

protocol DraftService: Sendable {
    func drafts(account: String?) async throws -> [DraftSummary]
    func openDraft(_ id: UUID, account: String?) async throws -> SharedDraft
    func saveDraft(_ mail: OutgoingMail, requestID: UUID) async throws -> SharedDraft
    func draftFile(_ file: UUID, draft: UUID, version: Int) async throws -> Data
    func discardDraft(_ id: UUID, version: Int) async throws
    func changeDelivery(_ action: DraftAction, id: UUID, version: Int) async throws -> Delivery
}

extension Mailbox {
    func serverDrafts(account: String?) async throws -> [DraftSummary] {
        try checkActive()
        return try await service.drafts(account: account)
    }

    // Both the browser and chat enter the same versioned editor. An offline
    // edit must stay intact until the user saves it or discards that copy.
    func openSharedDraft(_ id: UUID, account: String?) async throws -> OutgoingMail {
        try checkActive()
        let shared = try await service.openDraft(id, account: account)
        try checkActive()
        try await cache.acceptShared(shared)
        await reload()
        guard let mail = state.drafts.first(where: { $0.id == id })?.mail else {
            throw MailError.invalidResponse
        }
        return mail
    }

    func shareDraft(_ mail: OutgoingMail) async throws -> OutgoingMail {
        try await save(mail, send: false)
        try checkActive()
        guard let draft = state.drafts.first(where: { $0.id == mail.id }) else { throw MailError.busy }
        guard let saveID = draft.saveID else { return draft.mail }
        let upload = try await cache.forUpload(mail.id)
        return try await uploadDraft(upload, saveID: saveID)
    }

    func uploadDraft(_ mail: OutgoingMail, saveID: UUID) async throws -> OutgoingMail {
        try checkActive()
        let saved = try await service.saveDraft(mail, requestID: saveID)
        try await cache.acceptShared(saved, saving: saveID)
        await reload()
        guard let result = state.drafts.first(where: { $0.id == mail.id }) else {
            throw MailError.invalidResponse
        }
        return result.mail
    }

    func draftFile(_ file: OutgoingFile, in mail: OutgoingMail) async throws -> Data {
        if let data = file.data { return data }
        if let saved = try await cache.draftFile(file, in: mail.id) { return saved }
        guard let version = mail.version, file.onServer == true else { throw MailError.missingUpload }
        if offline { throw MailError.server(409, "Connect to download this file. It is still attached.") }
        try checkActive()
        let data = try await service.draftFile(file.id, draft: mail.id, version: version)
        try checkActive()
        try await cache.storeDraftFile(data, file: file, in: mail.id)
        return data
    }

    func discardSharedDraft(_ id: UUID, version: Int) async throws {
        try checkActive()
        try await service.discardDraft(id, version: version)
        try await cache.discardDraft(id)
        await reload()
    }

    func updateDelivery(_ action: DraftAction, draft: DraftSummary) async throws {
        try checkActive()
        let result = try await service.changeDelivery(action, id: draft.id, version: draft.version)
        try await cache.record([result])
        await reload()
    }
}

extension ServerAPI {
    private struct DraftRequest: Encodable {
        let action: String
        var id: UUID?
        var account: String?
        var version: Int?
        var file: UUID?
        var mail: OutgoingMail?
        var requestId: UUID?
        var confirmed: Bool?
        var checkedSent: Bool?
    }

    func drafts(account: String?) async throws -> [DraftSummary] {
        struct Result: Decodable { let drafts: [DraftSummary] }
        let result: Result = try await post("drafts", DraftRequest(action: "list", account: account))
        return result.drafts
    }

    func openDraft(_ id: UUID, account: String?) async throws -> SharedDraft {
        let request = DraftRequest(action: "open", id: id, account: account)
        let result: SharedDraft = try await post("drafts", request)
        guard result.mail.id == id, result.mail.version != nil,
            account == nil || result.mail.account == account
        else { throw MailError.invalidResponse }
        return result
    }

    func saveDraft(_ mail: OutgoingMail, requestID: UUID) async throws -> SharedDraft {
        var content = mail
        // An explicit empty list removes the last attachment.
        if content.files == nil { content.files = [] }
        let request = DraftRequest(action: "save", mail: content, requestId: requestID)
        let saved: SharedDraft = try await post("drafts", request)
        guard saved.mail.id == mail.id, saved.mail.account == mail.account,
            saved.mail.version == (mail.version ?? 0) + 1, saved.status == .draft
        else { throw MailError.invalidResponse }
        return saved
    }

    func draftFile(_ file: UUID, draft: UUID, version: Int) async throws -> Data {
        struct Result: Decodable { let data: Data }
        let request = DraftRequest(action: "file", id: draft, version: version, file: file)
        let result: Result = try await post("drafts", request)
        return result.data
    }

    func discardDraft(_ id: UUID, version: Int) async throws {
        struct Result: Decodable { let discarded: Bool }
        let request = DraftRequest(action: "discard", id: id, version: version)
        let result: Result = try await post("drafts", request)
        if !result.discarded { throw MailError.invalidResponse }
    }

    func changeDelivery(_ action: DraftAction, id: UUID, version: Int) async throws -> Delivery {
        let request: DraftRequest
        switch action {
        case .queue(let requestID):
            request = DraftRequest(
                action: "queue", id: id, version: version, requestId: requestID, confirmed: true)
        case .undo: request = DraftRequest(action: "undo", id: id, version: version)
        case .check: request = DraftRequest(action: "check", id: id, version: version)
        case .recover:
            request = DraftRequest(action: "recover", id: id, version: version, checkedSent: true)
        }
        let result: Delivery = try await post("drafts", request)
        guard result.id == id else { throw MailError.invalidResponse }
        return result
    }
}
