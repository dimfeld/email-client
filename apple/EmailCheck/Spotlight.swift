import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

struct SpotlightTarget: Codable {
    enum Item: Codable {
        case mail(ThreadID)
        case note(Int)
        case contact(String)
    }

    let server: String
    let item: Item

    init(server: String, item: Item) {
        self.server = server
        self.item = item
    }

    var identifier: String? { (try? JSONEncoder().encode(self))?.base64EncodedString() }

    init?(activity: NSUserActivity) {
        guard let encoded = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
            let data = Data(base64Encoded: encoded),
            let target = try? JSONDecoder().decode(Self.self, from: data)
        else { return nil }
        self = target
    }

    @MainActor func open(in navigation: MailNavigation, box: Mailbox) async {
        guard server == box.state.info.serverId else { return }
        navigation.panel = nil
        switch item {
        case .mail(let id):
            guard let thread = try? await box.cache.thread(id), let message = thread.messages.last else {
                box.alert = "This conversation is no longer saved."
                return
            }
            navigation.open(TodoSource(account: id.account, key: id.key, message: message.id))
        case .note(let id):
            guard let note = box.state.library?.notes.first(where: { $0.id == id }) else { return }
            navigation.open(note)
        case .contact(let id):
            guard let contact = box.state.library?.contacts.first(where: { $0.id == id }) else { return }
            navigation.account = contact.accountEmail
            navigation.contactSearch = ""
            navigation.destination = .organizer(.contacts)
            navigation.contactID = id
            navigation.compactColumn = .detail
        }
    }
}

@MainActor
final class SavedMailSpotlight {
    static let shared = SavedMailSpotlight()
    static let preference = "indexSavedMailInSpotlight"

    private let index = CSSearchableIndex(name: "Email Check", protectionClass: .complete)
    private let identifiersKey = "savedSpotlightIdentifiers"
    private var pending: [Entry]?
    private var processing = false

    private struct Entry: Equatable {
        let id: String
        let title: String
        let detail: String
        let type: UTType
    }
    private var previous: [String: Entry] = [:]

    func update(_ state: CachedMail?) {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        let enabled = UserDefaults.standard.object(forKey: Self.preference) as? Bool ?? true
        var entries: [Entry] = []
        if enabled, let state {
            let server = state.info.serverId
            func add(_ item: SpotlightTarget.Item, title: String, detail: String, type: UTType) {
                guard let id = SpotlightTarget(server: server, item: item).identifier else { return }
                entries.append(Entry(id: id, title: title, detail: String(detail.prefix(500)), type: type))
            }
            for row in state.rows.values {
                add(
                    .mail(row.id), title: row.subject, detail: Message.name(row.from) + " • " + row.snippet,
                    type: .emailMessage)
            }
            for note in state.library?.notes ?? [] {
                add(.note(note.id), title: note.label, detail: note.preview, type: .text)
            }
            for contact in state.library?.contacts ?? [] {
                add(
                    .contact(contact.id), title: contact.name,
                    detail: (contact.emails + contact.phones).joined(separator: ", "), type: .contact)
            }
        }
        pending = entries
        guard !processing else { return }
        processing = true
        Task { await process() }
    }

    private func process() async {
        defer { processing = false }
        while let entries = pending {
            pending = nil
            let priorIDs = Set(UserDefaults.standard.stringArray(forKey: identifiersKey) ?? [])
            let currentIDs = Set(entries.map(\.id))
            let removed = Array(priorIDs.subtracting(currentIDs))
            let changes = entries.filter { previous[$0.id] != $0 }.map { entry in
                let attributes = CSSearchableItemAttributeSet(contentType: entry.type)
                attributes.title = entry.title
                attributes.contentDescription = entry.detail
                let item = CSSearchableItem(
                    uniqueIdentifier: entry.id,
                    domainIdentifier: "email-check.saved", attributeSet: attributes)
                item.expirationDate = .distantFuture
                return item
            }
            do {
                UserDefaults.standard.set(Array(priorIDs.union(currentIDs)), forKey: identifiersKey)
                if !removed.isEmpty { try await index.deleteSearchableItems(withIdentifiers: removed) }
                if !changes.isEmpty { try await index.indexSearchableItems(changes) }
                previous = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                UserDefaults.standard.set(Array(currentIDs), forKey: identifiersKey)
            } catch {
                // The next sync can retry when protected data becomes available.
            }
        }
    }
}
