import Foundation

struct CacheInfo: Codable, Sendable {
    let serverId: String
    var accounts: [Account] = []
    var categories: [MailCategory] = []
    var calendarVisibility: [String: Bool]?
    var lastSync: Date?
    var extra: [ThreadID] = []
    private var pinnedIDs: Set<ThreadID>?
    var limit = 100
    var workOffline = false
    static let extraLimit = 500

    init(serverId: String) {
        self.serverId = serverId
    }

    var pinned: Set<ThreadID> {
        get { pinnedIDs ?? [] }
        set { pinnedIDs = newValue }
    }

    // Reserve the start of the server's extra window for explicit offline pins.
    var requestedExtras: [ThreadID] { Array(pinned) + extra }

    mutating func remember(_ ids: [ThreadID]) {
        var seen = pinned
        extra = Array(
            (ids + extra).filter { seen.insert($0).inserted }.prefix(Self.extraLimit - pinned.count))
    }

    mutating func forget(_ id: ThreadID) {
        extra.removeAll { $0 == id }
        pinned.remove(id)
    }
}

struct CachedMail: Sendable {
    var revision = 0
    var info: CacheInfo
    var rows: [ThreadID: ThreadSummary] = [:]
    var library: Library?
    var pending: [PendingChange] = []
    var newTodos: [PendingNewTodo] = []
    var drafts: [LocalDraft] = []
    var files = Set<FileRequest>()
    var fileBytes: Int64 = 0

    func missingFiles(in thread: MailThread) -> [(message: String, file: Attachment)] {
        thread.messages.flatMap { message in
            message.attachments.compactMap { file in
                let request = FileRequest(account: thread.id.account, message: message.id, id: file.id)
                return files.contains(request) ? nil : (message.id, file)
            }
        }
    }

    func list(account: String?, folder: MailFolder) -> [ThreadSummary] {
        rows.values.filter {
            (account == nil || $0.id.account == account) && folder.includes($0, pinned: info.pinned)
        }
        .sorted(by: folder.ordered)
    }
}

struct PendingNewTodo: Codable, Identifiable, Sendable {
    let id: UUID
    let item: Todo
    var error: String?
}

// Keep summaries in memory. Message bodies, the full-text index, downloaded files and
// the outbox share one SQLite transaction so a restart cannot lose a queued action.
actor MailCache {
    private let db: Database
    private(set) var state: CachedMail

    init(url: URL, serverId: String) throws {
        let db = try Database(url: url)
        try db.script(
            """
            CREATE TABLE IF NOT EXISTS state(key TEXT PRIMARY KEY, data BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS threads(
              key TEXT PRIMARY KEY, version TEXT NOT NULL, summary BLOB, content BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS files(
              id INTEGER PRIMARY KEY, thread TEXT NOT NULL REFERENCES threads(key) ON DELETE CASCADE,
              request BLOB NOT NULL, descriptor BLOB NOT NULL, content BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS byFileThread ON files(thread);
            CREATE TABLE IF NOT EXISTS draft_files(
              draft TEXT NOT NULL, id TEXT NOT NULL, content BLOB NOT NULL,
              PRIMARY KEY (draft, id)
            );
            \(MailIndex.schema)
            \(OrganizerIndex.schema)
            """)
        let info = try db.value(CacheInfo.self, for: "info") ?? CacheInfo(serverId: serverId)
        guard info.serverId == serverId else { throw MailError.wrongServer }
        try db.save(info, for: "info")
        var state = CachedMail(info: info)
        state.pending = try db.value([PendingChange].self, for: "pending") ?? []
        state.newTodos = try db.value([PendingNewTodo].self, for: "newTodos") ?? []
        state.drafts = try db.value([LocalDraft].self, for: "drafts") ?? []
        state.library = try db.value(Library.self, for: "library")
        try db.transaction { try OrganizerIndex.update(from: nil, to: state.library, in: db) }
        let rows = try db.query("SELECT summary FROM threads WHERE summary IS NOT NULL") {
            try $0.decode(ThreadSummary.self)
        }
        // Upgrade summaries saved before bulk selection, including when offline.
        try db.transaction {
            for row in rows {
                if row.targets != nil {
                    state.rows[row.id] = row
                    continue
                }
                let key = Database.Value.text(row.id.storageKey)
                let raw = try db.query("SELECT content FROM threads WHERE key = ?", [key]) {
                    try $0.decode(MailThread.self)
                }.first
                if let summary = raw?.applying(state.pending).summary {
                    state.rows[row.id] = summary
                    try db.run("UPDATE threads SET summary = ? WHERE key = ?", [try .encode(summary), key])
                }
            }
        }
        let files = try db.query("SELECT request, length(content) FROM files") {
            (try $0.decode(FileRequest.self), $0.number(1))
        }
        for (request, count) in files {
            state.files.insert(request)
            state.fileBytes += count
        }
        self.db = db
        self.state = state
    }

    private func update(_ write: (inout CachedMail) throws -> Void) throws {
        var next = state
        try db.transaction { try write(&next) }
        next.revision += 1
        state = next
    }

    private func original(_ id: ThreadID) throws -> MailThread? {
        try db.query("SELECT content FROM threads WHERE key = ?", [.text(id.storageKey)]) {
            try $0.decode(MailThread.self)
        }.first
    }

    func thread(_ id: ThreadID) throws -> MailThread? {
        guard let raw = try original(id) else { return nil }
        let result = raw.applying(state.pending)
        return result.messages.isEmpty ? nil : result
    }

    func search(_ text: String, account: String?) throws -> [ThreadSummary] {
        let keys = try MailIndex.search(text, account: account, in: db)
        let rows = Dictionary(uniqueKeysWithValues: state.rows.values.map { ($0.id.storageKey, $0) })
        return keys.compactMap { rows[$0] }
    }

    func searchOrganizer(_ text: String) throws -> OrganizerMatches {
        try OrganizerIndex.search(text, in: db)
    }

    func suggestionSource(account: String?, domains: [String]? = nil) throws -> SearchSuggestionSource {
        try SearchSuggestionSource(
            contacts: state.library?.contacts ?? [], account: account,
            domains: domains ?? MailIndex.domains(account: account, in: db))
    }

    func saveLibrary(_ library: Library) throws {
        try update { next in
            next.library = library
            try db.save(library, for: "library")
            try OrganizerIndex.update(from: state.library, to: library, in: db)
        }
    }

    func setVisibility(_ visible: Bool, calendars: [MailCalendar]) throws {
        try update { next in
            var overrides = next.info.calendarVisibility ?? [:]
            for calendar in calendars { overrides[calendar.id] = visible }
            next.info.calendarVisibility = overrides
            try db.save(next.info, for: "info")
        }
    }

    func changed(_ versions: [ThreadVersion]) throws -> [ThreadID] {
        let saved = try db.query("SELECT key, version FROM threads") { ($0.text(0), $0.text(1)) }
        let local = Dictionary(uniqueKeysWithValues: saved)
        return versions.filter { local[$0.id.storageKey] != $0.version }.map(\.id)
    }

    private func remove(_ id: ThreadID, from next: inout CachedMail) throws {
        try reconcileFiles(of: id, keeping: [], in: &next)
        try db.run("DELETE FROM threads WHERE key = ?", [.text(id.storageKey)])
        next.rows.removeValue(forKey: id)
        next.info.forget(id)
    }

    private func store(_ raw: MailThread, in next: inout CachedMail) throws {
        guard !raw.messages.isEmpty, Set(raw.messages.map(\.id)).count == raw.messages.count else {
            throw MailError.invalidResponse
        }
        let key = Database.Value.text(raw.id.storageKey)
        try db.run(
            """
            INSERT INTO threads(key, version, content) VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET version = excluded.version, content = excluded.content
            """, [key, .text(raw.version), try .encode(raw)])
        try project(raw.applying(next.pending), in: &next)
        try reconcileFiles(of: raw.id, keeping: raw.messages, in: &next)
    }

    private func project(_ visible: MailThread, in next: inout CachedMail) throws {
        let summary = visible.summary
        let key = Database.Value.text(visible.id.storageKey)
        if let summary {
            try db.run("UPDATE threads SET summary = ? WHERE key = ?", [try .encode(summary), key])
        } else {
            try db.run("UPDATE threads SET summary = NULL WHERE key = ?", [key])
        }
        next.rows[visible.id] = summary
        try MailIndex.replace(visible, in: db)
    }

    // Save each page before requesting the next one. Missing rows were deleted on
    // the server between the manifest and the request for the corresponding bodies.
    func accept(_ page: [MailThread], requested: [ThreadID], remember: Bool = false) throws {
        let ids = Set(page.map(\.id))
        guard ids.isSubset(of: requested), ids.count == page.count else { throw MailError.invalidResponse }
        try update { next in
            for id in requested where !ids.contains(id) { try remove(id, from: &next) }
            for item in page { try store(item, in: &next) }
            if remember { next.info.remember(page.map(\.id)) }
            if remember || ids.count != requested.count { try db.save(next.info, for: "info") }
        }
    }

    func begin(_ manifest: Manifest) throws {
        guard manifest.serverId == state.info.serverId else { throw MailError.wrongServer }
        try update { next in
            next.info.accounts = manifest.accounts
            next.info.categories = manifest.categories
            try db.save(next.info, for: "info")
        }
    }

    // Never evict the previous working set after a partial or failed refresh.
    func finish(_ manifest: Manifest, library: Library?, requestedExtras: [ThreadID]? = nil) throws {
        guard manifest.serverId == state.info.serverId else { throw MailError.wrongServer }
        var keep = Set(manifest.threads.map(\.id))
        // An attachment download or a pin can finish while the manifest is in flight.
        // A missing ID indicates deletion only if the server was asked about it.
        let requested = Set(requestedExtras ?? state.info.requestedExtras)
        keep.formUnion(state.info.requestedExtras.filter { !requested.contains($0) })
        try update { next in
            if let library {
                next.library = library
                try db.save(library, for: "library")
                try OrganizerIndex.update(from: state.library, to: library, in: db)
            }
            let pending = Set(next.pending.map(\.change.thread))
            for id in next.rows.keys where !keep.contains(id) && !pending.contains(id) {
                try remove(id, from: &next)
            }
            next.info.extra.removeAll { !keep.contains($0) }
            next.info.pinned.formIntersection(keep)
            next.info.lastSync = Date()
            try db.save(next.info, for: "info")
        }
    }

    func setOptions(limit: Int, workOffline: Bool) throws {
        try update { next in
            next.info.limit = min(max(limit, 1), 1000)
            next.info.workOffline = workOffline
            try db.save(next.info, for: "info")
        }
    }

    func remember(_ ids: [ThreadID]) throws {
        try update { next in
            next.info.remember(ids)
            try db.save(next.info, for: "info")
        }
    }

    func rememberSavedSource(_ source: TodoSource) throws -> Bool {
        guard try thread(source.thread)?.messages.contains(where: { $0.id == source.message }) == true else {
            return false
        }
        try remember([source.thread])
        return true
    }

    func setPinned(_ id: ThreadID, pinned: Bool) throws {
        guard state.rows[id] != nil else { throw MailError.missingThread }
        guard state.info.pinned.contains(id) != pinned else { return }
        try update { next in
            if pinned {
                guard next.info.pinned.count < CacheInfo.extraLimit else { throw MailError.pinLimit }
                next.info.pinned.insert(id)
                next.info.remember([])
            } else {
                next.info.pinned.remove(id)
                next.info.remember([id])
            }
            try db.save(next.info, for: "info")
        }
    }

    @discardableResult
    func enqueue(_ action: MailAction, thread id: ThreadID, until: Date? = nil, notBefore: Date? = nil) throws
        -> PendingChange?
    {
        guard let raw = try original(id) else { throw MailError.missingThread }
        guard var item = raw.applying(state.pending).change(action, until: until) else { return nil }
        item.notBefore = notBefore
        try update { next in
            next.pending.append(item)
            try db.save(next.pending, for: "pending")
            try store(raw, in: &next)
        }
        return item
    }

    func enqueueNotification(_ item: PendingChange) throws {
        guard !state.pending.contains(where: { $0.id == item.id }) else { return }
        let thread = try original(item.change.thread)
        try update { next in
            next.pending.append(item)
            try db.save(next.pending, for: "pending")
            if let thread { try store(thread, in: &next) }
        }
    }

    func queueNewTodo(_ item: PendingNewTodo) throws {
        guard !state.newTodos.contains(where: { $0.id == item.id }) else { return }
        try update { next in
            next.newTodos.append(item)
            try db.save(next.newTodos, for: "newTodos")
        }
    }

    func finishNewTodo(_ id: UUID) throws {
        try update { next in
            next.newTodos.removeAll { $0.id == id }
            try db.save(next.newTodos, for: "newTodos")
        }
    }

    func markNewTodo(_ id: UUID, error: String?) throws {
        guard let index = state.newTodos.firstIndex(where: { $0.id == id }) else { return }
        try update { next in
            next.newTodos[index].error = error
            try db.save(next.newTodos, for: "newTodos")
        }
    }

    // Commit the entire selection once. Each thread retains an independent
    // request ID so a rejection does not require replaying other threads.
    func enqueueBulk(_ action: MailAction, targets: [SelectedMessages], notBefore: Date) throws
        -> [PendingChange]
    {
        guard action == .delete || action == .archive else { return [] }
        var seen = Set<ThreadID>()
        var changes: [PendingChange] = []
        try update { next in
            for target in targets where seen.insert(target.thread).inserted {
                guard let raw = try original(target.thread) else { continue }
                let visible = raw.applying(state.pending)
                var selected = visible
                selected.messages.removeAll { !target.messages.contains($0.id) }
                guard let item = selected.change(action) else { continue }
                // The native endpoint accepts at most 1,000 messages per request.
                let ids = item.change.messages
                let start = changes.count
                for offset in stride(from: 0, to: ids.count, by: 1000) {
                    let change = MailChange(id: UUID(), thread: target.thread,
                        messages: Array(ids[offset..<min(offset + 1000, ids.count)]),
                        action: action, wakeAt: nil)
                    changes.append(PendingChange(change: change, subject: item.subject, notBefore: notBefore))
                }
                try project(visible.applying(Array(changes[start...])), in: &next)
            }
            next.pending.append(contentsOf: changes)
            try db.save(next.pending, for: "pending")
        }
        return changes
    }

    func undoChange(_ id: UUID) throws -> Bool { try undoChanges([id]) }

    func undoChanges(_ ids: Set<UUID>) throws -> Bool {
        let items = state.pending.filter { ids.contains($0.id) }
        let now = Date()
        guard !ids.isEmpty, items.count == ids.count,
            items.allSatisfy({
                [.delete, .archive].contains($0.change.action) && ($0.notBefore ?? .distantPast) > now
            }) else { return false }
        try update { next in
            next.pending.removeAll { ids.contains($0.id) }
            try db.save(next.pending, for: "pending")
            for thread in Set(items.map(\.change.thread)) {
                if let raw = try original(thread) { try project(raw.applying(next.pending), in: &next) }
            }
        }
        return true
    }

    func acknowledge(_ change: MailChange, response: MailThread?) throws {
        guard response == nil || response?.id == change.thread else { throw MailError.invalidResponse }
        try update { next in
            next.pending.removeAll { $0.id == change.id }
            try db.save(next.pending, for: "pending")
            if let response {
                try store(response, in: &next)
                next.info.remember([response.id])
            } else {
                try remove(change.thread, from: &next)
            }
            try db.save(next.info, for: "info")
        }
    }

    func markChange(_ id: UUID, error: String?) throws {
        guard let index = state.pending.firstIndex(where: { $0.id == id }) else { return }
        try update { next in
            next.pending[index].error = error
            try db.save(next.pending, for: "pending")
        }
    }

    func discardChange(_ change: MailChange) throws {
        try update { next in
            next.pending.removeAll { $0.id == change.id }
            try db.save(next.pending, for: "pending")
            if let raw = try original(change.thread) {
                try store(raw, in: &next)
            }
        }
    }

    private func editDrafts(_ edit: (inout [LocalDraft]) throws -> Void) throws {
        try update { next in
            let original = Set(next.drafts.map(\.id))
            try edit(&next.drafts)
            for removed in original.subtracting(next.drafts.map(\.id)) {
                try db.run("DELETE FROM draft_files WHERE draft = ?", [.text(removed.uuidString)])
            }
            next.drafts.sort { $0.updatedAt > $1.updatedAt }
            try db.save(next.drafts, for: "drafts")
        }
    }

    func saveDraft(_ mail: OutgoingMail, send: Bool) throws {
        try editDrafts { drafts in
            let previous = drafts.first(where: { $0.id == mail.id })
            if let previous, !previous.canEdit { throw MailError.busy }
            guard previous?.mail.version == mail.version else {
                throw MailError.server(409, "Reopen the latest draft before you save.")
            }
            if mail.isEmpty && mail.version == nil && !send {
                drafts.removeAll { $0.id == mail.id }
                return
            }
            var saved = mail
            let oldFiles = Set((previous?.mail.files ?? []).map(\.id))
            var files = mail.files ?? []
            let uploads = files.filter { $0.onServer != true }
            guard files.count <= OutgoingFile.countLimit,
                uploads.reduce(0, { $0 + $1.size }) <= OutgoingFile.byteLimit
            else { throw MailError.attachmentLimit }
            let draft = Database.Value.text(mail.id.uuidString)
            for removed in oldFiles.subtracting(files.map(\.id)) {
                try db.run(
                    "DELETE FROM draft_files WHERE draft = ? AND id = ?", [draft, .text(removed.uuidString)])
            }
            for i in files.indices {
                if files[i].onServer == true {
                    guard mail.version != nil, previous?.mail.files?.contains(files[i]) == true
                    else { throw MailError.missingUpload }
                    continue
                }
                if !oldFiles.contains(files[i].id) {
                    guard let data = files[i].data, data.count == files[i].size else {
                        throw MailError.missingUpload
                    }
                    try db.run(
                        "INSERT INTO draft_files(draft, id, content) VALUES (?, ?, ?)",
                        [draft, .text(files[i].id.uuidString), .bytes(data)])
                }
                files[i].data = nil
            }
            saved.files = files.isEmpty ? nil : files
            let saveID = previous?.mail == saved ? previous?.saveID : UUID()
            drafts.removeAll { $0.id == mail.id }
            drafts.append(LocalDraft(
                mail: saved, status: send ? .waiting : .editing,
                saveID: saveID, queueID: send && mail.version != nil ? UUID() : nil))
        }
    }

    // Store the server version and its exact attachment IDs in one transaction.
    // Do not replace a newer local edit while a request is in flight.
    func acceptShared(_ shared: SharedDraft, saving saveID: UUID? = nil) throws {
        var mail = shared.mail
        guard let sharedVersion = mail.version, shared.status == .draft || shared.status == .failed,
            (mail.files ?? []).allSatisfy({ $0.onServer == true && $0.data == nil })
        else { throw MailError.server(409, "Review the current delivery status in Drafts.") }
        if mail.files?.isEmpty == true { mail.files = nil }
        try editDrafts { drafts in
            let prior = drafts.first { $0.id == mail.id }
            if let saveID {
                guard prior?.saveID == saveID else { throw MailError.busy }
            } else if let prior {
                guard !prior.hasLocalEdits, !prior.needsSubmission, !prior.needsStatus else {
                    throw MailError.server(409, "Review the pending copy on this device first.")
                }
                if let version = prior.mail.version, version > sharedVersion { throw MailError.busy }
            }
            let remaining = Set((mail.files ?? []).map(\.id))
            for old in prior?.mail.files ?? [] where !remaining.contains(old.id) {
                try db.run("DELETE FROM draft_files WHERE draft = ? AND id = ?",
                    [.text(mail.id.uuidString), .text(old.id.uuidString)])
            }
            drafts.removeAll { $0.id == mail.id }
            let submitting = prior?.status == .submitting
            drafts.append(LocalDraft(mail: mail, status: submitting ? .submitting : .editing,
                queueID: submitting ? prior?.queueID : nil))
        }
    }

    func draftFile(_ file: OutgoingFile, in id: UUID) throws -> Data? {
        try db.query("SELECT content FROM draft_files WHERE draft = ? AND id = ?",
            [.text(id.uuidString), .text(file.id.uuidString)]) { $0.bytes(0) }.first
    }

    func storeDraftFile(_ content: Data, file: OutgoingFile, in id: UUID) throws {
        guard content.count == file.size,
            state.drafts.first(where: { $0.id == id })?.mail.files?.contains(file) == true
        else { throw MailError.unavailableFile }
        try db.run("INSERT OR REPLACE INTO draft_files(draft, id, content) VALUES (?, ?, ?)",
            [.text(id.uuidString), .text(file.id.uuidString), .bytes(content)])
    }

    func forUpload(_ id: UUID) throws -> OutgoingMail {
        guard var mail = state.drafts.first(where: { $0.id == id })?.mail else { throw MailError.busy }
        mail.files = try mail.files?.map { file in
            if file.onServer == true { return file }
            var file = file
            file.data = try draftFile(file, in: id)
            guard file.data?.count == file.size else { throw MailError.missingUpload }
            return file
        }
        return mail
    }

    func discardDraft(_ id: UUID) throws {
        try editDrafts { drafts in
            drafts.removeAll {
                $0.id == id && ($0.canEdit || [.draft, .failed, .uncertain].contains($0.status))
            }
        }
    }

    func cancelWaiting(_ id: UUID) throws {
        try editDrafts { drafts in
            guard let index = drafts.firstIndex(where: { $0.id == id && $0.status == .waiting }) else {
                throw MailError.busy
            }
            drafts[index].status = .editing
        }
    }

    func claim(_ id: UUID) throws -> OutgoingMail? {
        guard let i = state.drafts.firstIndex(where: { $0.id == id && $0.needsSubmission }) else {
            return nil
        }
        let mail = try forUpload(id)
        try editDrafts { $0[i].status = .submitting }
        return mail
    }

    func reject(_ id: UUID, reason: String) throws {
        guard let i = state.drafts.firstIndex(where: { $0.id == id }) else { return }
        try editDrafts { drafts in
            drafts[i].status = .editing
            drafts[i].error = reason
        }
    }

    func record(_ deliveries: [Delivery]) throws {
        try editDrafts { drafts in
            for delivery in deliveries {
                guard let index = drafts.firstIndex(where: { $0.id == delivery.id }) else { continue }
                // An older status request can arrive after Undo Send has restored a draft.
                guard ![.editing, .draft, .waiting].contains(drafts[index].status) else { continue }
                switch delivery.status {
                case .sent: drafts.remove(at: index)
                case .editing, .submitting, .waiting: throw MailError.invalidResponse
                default:
                    drafts[index].status = delivery.status
                    drafts[index].sendAt = delivery.sendAt
                    if let version = delivery.version { drafts[index].queuedVersion = version }
                    drafts[index].error = nil
                }
            }
        }
    }

    private func reconcileFiles(of id: ThreadID, keeping messages: [Message], in next: inout CachedMail)
        throws
    {
        guard !next.files.isEmpty else { return }
        let saved = try db.query(
            "SELECT request, descriptor, length(content) FROM files WHERE thread = ?", [.text(id.storageKey)]
        ) { (try $0.decode(FileRequest.self), try $0.decode(Attachment.self, 1), $0.number(2)) }
        for (request, descriptor, size) in saved {
            let message = messages.first { $0.id == request.message }
            if message?.attachments.contains(descriptor) != true {
                try db.run("DELETE FROM files WHERE id = ?", [.number(Int64(request.id))])
                next.files.remove(request)
                next.fileBytes -= size
            }
        }
    }

    func saveFile(_ content: Data, request: FileRequest, for id: ThreadID, descriptor: Attachment) throws {
        let message = try original(id)?.messages.first { $0.id == request.message }
        guard request.account == id.account, request.id == descriptor.id,
            message?.attachments.contains(descriptor) == true
        else { throw MailError.unavailableFile }
        if state.files.contains(request) { return }
        try update { next in
            try db.run(
                "INSERT INTO files(id, thread, request, descriptor, content) VALUES (?, ?, ?, ?, ?)",
                [
                    .number(Int64(request.id)), .text(id.storageKey), try .encode(request),
                    try .encode(descriptor), .bytes(content),
                ])
            next.files.insert(request)
            next.fileBytes += Int64(content.count)
            next.info.remember([id])
            try db.save(next.info, for: "info")
        }
    }

    func file(_ request: FileRequest) throws -> Data? {
        guard state.files.contains(request) else { return nil }
        return try db.query("SELECT content FROM files WHERE id = ?", [.number(Int64(request.id))]) {
            $0.bytes(0)
        }.first
    }

    func clearFiles() throws {
        try update { next in
            try db.run("DELETE FROM files")
            next.files.removeAll()
            next.fileBytes = 0
        }
        try db.compact()
    }

    func clearMail() throws {
        guard state.pending.isEmpty else { throw MailError.pendingWork }
        try update { next in
            try db.run("DELETE FROM threads")
            try db.run("DELETE FROM state WHERE key = 'library'")
            next.rows.removeAll()
            next.library = nil
            try OrganizerIndex.update(from: state.library, to: nil, in: db)
            next.info.calendarVisibility = nil
            next.info.extra.removeAll()
            next.info.pinned.removeAll()
            next.info.lastSync = nil
            next.files.removeAll()
            next.fileBytes = 0
            try db.save(next.info, for: "info")
        }
        try db.compact()
    }
}
