import Foundation
import Observation

@MainActor
@Observable
final class Mailbox {
    @ObservationIgnored let service: any MailService
    @ObservationIgnored let cache: MailCache
    @ObservationIgnored let avatars = AvatarCache()
    @ObservationIgnored private var pendingScopes = Set<String>()
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var delayedRefresh: Task<Void, Never>?
    @ObservationIgnored private var delayedDeadline: Date?
    @ObservationIgnored private var activeScenes = Set<UUID>()
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var eventRefresh: Task<Void, Never>?
    @ObservationIgnored private var eventScopes = Set<String>()
    @ObservationIgnored private var libraryWaiters: [CheckedContinuation<Void, Never>] = []
    private var updatingLibrary = false

    private(set) var state: CachedMail
    private(set) var syncing = false
    private(set) var loadingPage = false
    private(set) var progress: String?
    private(set) var connectionError: String?
    private(set) var syncWarning: String?
    private(set) var unreadUsefulCount: Int?
    // These two lists load on demand. The manifest does not contain their versions.
    private(set) var draftListRevision = 0
    private(set) var importanceRevision = 0
    var alert: String?

    var busy: Bool { syncing || loadingPage || updatingLibrary }
    var offline: Bool { state.info.workOffline || connectionError != nil }
    var pendingCount: Int {
        state.pending.count + state.newTodos.count + state.drafts.filter(\.needsSubmission).count
    }
    var needsFrequentUpdates: Bool {
        state.drafts.contains { $0.status == .queued || $0.status == .sending }
    }

    init(cache: MailCache, service: any MailService) async throws {
        self.cache = cache
        self.service = service
        let initial = await cache.state
        guard initial.info.serverId == service.serverId else { throw MailError.wrongServer }
        self.state = initial
        scheduleDelayedRefresh()
    }

    func reload() async {
        let latest = await cache.state
        if latest.revision >= state.revision { state = latest }
        scheduleDelayedRefresh()
    }

    func checkActive() throws {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
        if state.info.workOffline { throw MailError.offline }
    }

    func stop() {
        stopped = true
        delayedRefresh?.cancel()
        updateListener()
    }

    // Several iPad windows can use the same mailbox. Keep one subscription until
    // the last online window leaves the foreground.
    func setLiveUpdates(_ active: Bool, scene: UUID) {
        if active { activeScenes.insert(scene) } else { activeScenes.remove(scene) }
        updateListener()
    }

    private func updateListener() {
        guard !stopped, !state.info.workOffline, !activeScenes.isEmpty else {
            listener?.cancel()
            listener = nil
            eventRefresh?.cancel()
            eventRefresh = nil
            eventScopes.removeAll()
            return
        }
        guard listener == nil else { return }
        listener = Task { [weak self, service] in
            var delay = 2
            while !Task.isCancelled {
                let start = ContinuousClock.now
                do {
                    try await service.stateChanges { [weak self] scopes in
                        await self?.serverChanged(scopes)
                    }
                } catch {
                    // The normal manifest poll still runs if a proxy or an older
                    // server cannot stream. Report connection errors through it.
                    if Task.isCancelled { return }
                }
                if start.duration(to: .now) > .seconds(60) { delay = 2 }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                delay = min(delay * 2, 60)
            }
        }
    }

    private func serverChanged(_ scopes: Set<String>) {
        guard !Task.isCancelled, listener != nil, scopes != ["backfill"] else { return }
        // The first frame on every connection is "all". A manifest check picks
        // up missed changes and only downloads new versions. Bound the delay
        // even during a continuous import.
        eventScopes.formUnion(scopes)
        guard eventRefresh == nil else { return }
        eventRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }
            eventRefresh = nil
            pendingScopes.formUnion(eventScopes)
            eventScopes.removeAll()
            await syncPendingScopes()
        }
    }

    func refresh() async {
        pendingScopes.insert("all")
        await syncPendingScopes()
    }

    private func syncPendingScopes() async {
        guard !stopped, !state.info.workOffline, !syncing, !loadingPage, !pendingScopes.isEmpty else { return }
        syncing = true
        defer {
            syncing = false
            progress = nil
        }
        repeat {
            let changes = pendingScopes
            pendingScopes.removeAll()
            syncWarning = nil
            do {
                try checkActive()
                try await flushChanges()
                try await flushDrafts()
                try checkActive()
                progress = "Checking mail"
                let info = state.info
                let extras = info.requestedExtras
                let manifest = try await service.manifest(limit: info.limit, extra: extras)
                try checkActive()
                try await cache.begin(manifest)
                unreadUsefulCount = manifest.unreadUsefulCount
                connectionError = nil
                await reload()
                try await download(manifest.threads)
                try await withLibrary {
                    var library: Library?
                    if manifest.libraryVersion != state.library?.version {
                        progress = "Updating organizer"
                        library = try await service.library()
                    }
                    try checkActive()
                    try await cache.finish(manifest, library: library, requestedExtras: extras)
                    await reload()
                }
                try await flushNewTodos()
                if !changes.isDisjoint(with: ["all", "drafts"]) { draftListRevision += 1 }
                if !changes.isDisjoint(with: ["all", "accounts"]) { importanceRevision += 1 }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled && !state.info.workOffline {
                    connectionError = error.localizedDescription
                }
                await reload()
                return
            }
            await reload()
        } while !pendingScopes.isEmpty
    }

    // A sync can start while an editor saves. Serialize the library requests and
    // their commits so a slower response cannot replace a more recent edit.
    private func withLibrary<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        if updatingLibrary {
            await withCheckedContinuation { libraryWaiters.append($0) }
        }
        updatingLibrary = true
        defer {
            if libraryWaiters.isEmpty {
                updatingLibrary = false
            } else {
                libraryWaiters.removeFirst().resume()
            }
        }
        try checkActive()
        return try await operation()
    }

    func refreshLibrary() async throws {
        try await withLibrary {
            let library = try await service.library()
            try checkActive()
            try await cache.saveLibrary(library)
            await reload()
        }
    }

    @discardableResult
    func editOrganizer(_ change: OrganizerChange, id: UUID = UUID()) async throws -> Int? {
        try await withLibrary {
            guard let current = state.library else { throw MailError.invalidResponse }
            let request = OrganizerRequest(id: id, version: current.version, change: change)
            let result = try await service.editOrganizer(request)
            try await cache.saveLibrary(result.applying(request, to: current))
            await reload()
            return result.itemId
        }
    }

    private func flushNewTodos() async throws {
        for item in state.newTodos where item.error == nil {
            do {
                try await editOrganizer(.createTodo(item.item), id: item.id)
                try await cache.finishNewTodo(item.id)
            } catch let error as MailError where error.needsAttention {
                try await cache.markNewTodo(item.id, error: error.localizedDescription)
            }
            await reload()
        }
    }

    func reviewNewTodo(_ item: PendingNewTodo, discard: Bool) async {
        guard !busy else { return }
        do {
            if discard { try await cache.finishNewTodo(item.id) }
            else { try await cache.markNewTodo(item.id, error: nil) }
            await reload()
            if !discard { scheduleRefresh() }
        } catch { alert = error.localizedDescription }
    }

    func calendarEvents(start: String, end: String) async throws -> [CalendarEntry] {
        try checkActive()
        return try await service.events(start: start, end: end)
    }

    func searchDomains(account: String?) async throws -> [String] {
        try checkActive()
        return try await service.searchDomains(account: account)
    }

    func setVisibility(_ visible: Bool, calendars: [MailCalendar]) async {
        do {
            try await cache.setVisibility(visible, calendars: calendars)
            await reload()
        } catch { alert = error.localizedDescription }
    }

    func changeInvitation(_ event: CalendarEntry, action: InvitationAction) async throws -> CalendarEntry {
        try await withLibrary {
            guard var library = state.library else { throw MailError.invalidResponse }
            let saved = try await service.invitation(InvitationRequest(event: event, action: action))
            guard saved.id == event.id else { throw MailError.invalidResponse }
            library.invitations?.removeAll { $0.id == saved.id }
            if let index = library.events.firstIndex(where: { $0.id == saved.id }) {
                library.events[index] = saved
            }
            // Keep the prior version so the next sync can include other calendar changes.
            try await cache.saveLibrary(library)
            await reload()
            return saved
        }
    }

    func openSource(_ source: TodoSource) async throws {
        let id = source.thread
        if try await cache.thread(id)?.messages.contains(where: { $0.id == source.message }) == true {
            return
        }
        try checkActive()
        let threads = try await service.threads([id])
        try checkActive()
        guard let thread = threads.first, thread.id == id,
            thread.messages.contains(where: { $0.id == source.message })
        else { throw MailError.missingThread }
        try await cache.accept([thread], requested: [id])
        try await cache.remember([id])
        await reload()
        guard state.rows[id] != nil else { throw MailError.missingThread }
    }

    private func download(_ versions: [ThreadVersion]) async throws {
        let changes = try await cache.changed(versions)
        for start in stride(from: 0, to: changes.count, by: 25) {
            try checkActive()
            progress = "Saving mail \(start) of \(changes.count)"
            let ids = Array(changes[start..<min(start + 25, changes.count)])
            let page = try await service.threads(ids)
            try checkActive()
            try await cache.accept(page, requested: ids)
            await reload()
        }
    }

    // Keep changes to the same conversation in order. A rejected change on
    // one thread must not block a different thread or a read-only refresh.
    private func flushChanges() async throws {
        var blocked = Set<ThreadID>()
        for item in state.pending {
            let change = item.change
            let current = await cache.state.pending.first { $0.id == item.id }
            guard let current else { continue }
            if let deadline = current.notBefore, deadline > Date() {
                blocked.insert(change.thread)
                continue
            }
            if current.error != nil || blocked.contains(change.thread) {
                blocked.insert(change.thread)
                continue
            }
            try checkActive()
            progress = "Applying changes"
            do {
                let updated = try await service.change(change)
                try await cache.acknowledge(change, response: updated)
            } catch let error as MailError where error.needsAttention {
                blocked.insert(change.thread)
                try await cache.markChange(change.id, error: error.localizedDescription)
            } catch MailError.server(let code, let message) where code >= 500 || code == 429 {
                syncWarning = message
                break
            }
            await reload()
        }
    }

    private func flushDrafts() async throws {
        let statusIDs = state.drafts.filter(\.needsStatus).map(\.id)
        for start in stride(from: 0, to: statusIDs.count, by: 100) {
            try checkActive()
            let ids = Array(statusIDs[start..<min(start + 100, statusIDs.count)])
            let statuses = try await service.delivery(ids)
            let missing = Set(ids).subtracting(statuses.map(\.id))
            try await cache.record(
                statuses + missing.map { Delivery(id: $0, status: .uncertain, sendAt: nil) })
            await reload()
        }
        for draft in state.drafts where draft.needsSubmission {
            try checkActive()
            let mail: OutgoingMail
            do {
                guard let claimed = try await cache.claim(draft.id) else { continue }
                mail = claimed
            } catch MailError.missingUpload {
                try await cache.reject(draft.id, reason: MailError.missingUpload.localizedDescription)
                await reload()
                continue
            }
            progress = "Checking outbox"
            await reload()
            do {
                let result: Delivery
                if mail.version != nil {
                    guard let current = await cache.state.drafts.first(where: { $0.id == mail.id }),
                        let queueID = current.queueID else { throw MailError.invalidResponse }
                    var saved = mail
                    if let saveID = current.saveID {
                        saved = try await uploadDraft(mail, saveID: saveID)
                    }
                    // Persist the saved version before requesting delivery. Never
                    // queue new edits from another client on a retry.
                    try checkActive()
                    guard let version = saved.version else { throw MailError.invalidResponse }
                    result = try await service.changeDelivery(.queue(queueID), id: mail.id, version: version)
                } else {
                    result = try await service.submit(mail)
                }
                guard result.id == mail.id else { throw MailError.invalidResponse }
                try await cache.record([result])
            } catch let error as MailError where error.needsAttention {
                try await cache.reject(mail.id, reason: error.localizedDescription)
                alert = "The server did not accept this message. \(error.localizedDescription)"
            } catch MailError.server(let code, let message) where code >= 500 || code == 429 {
                syncWarning = message
                break
            }
            await reload()
        }
    }

    func loadPage(_ query: ListQuery) async throws -> MailPage {
        guard !busy else { throw MailError.busy }
        try checkActive()
        loadingPage = true
        defer {
            loadingPage = false
            progress = nil
            if !pendingScopes.isEmpty { Task { await syncPendingScopes() } }
        }
        let result = try await service.list(query)
        try await download(result.threads)
        try await cache.remember(result.threads.map(\.id))
        await reload()
        return result
    }

    private func scheduleRefresh() {
        Task { await refresh() }
    }

    private func scheduleDelayedRefresh() {
        let deadlines = state.pending.compactMap(\.notBefore)
        if let delayedDeadline, deadlines.contains(delayedDeadline), !stopped, !state.info.workOffline {
            return
        }
        delayedRefresh?.cancel()
        delayedRefresh = nil
        delayedDeadline = nil
        guard !stopped, !state.info.workOffline,
            let deadline = deadlines.filter({ $0 > Date() }).min()
        else { return }
        delayedDeadline = deadline
        delayedRefresh = Task { [weak self] in
            let delay = max(0, deadline.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.delayedRefresh = nil
            self?.delayedDeadline = nil
            await self?.refresh()
        }
    }

    func undoableChange(_ action: MailAction, thread id: ThreadID) async -> PendingChange? {
        guard action == .delete || action == .archive else { return nil }
        do {
            let item = try await cache.enqueue(action, thread: id, notBefore: Date().addingTimeInterval(8))
            await reload()
            scheduleRefresh()
            return item
        } catch {
            alert = error.localizedDescription
            return nil
        }
    }

    func undoableChanges(_ action: MailAction, targets: [SelectedMessages]) async -> ChangeGroup? {
        guard !targets.isEmpty else { return nil }
        do {
            let items = try await cache.enqueueBulk(
                action, targets: targets, notBefore: Date().addingTimeInterval(8))
            await reload()
            guard let group = ChangeGroup(items, requested: targets.count) else {
                alert = "The selected messages are no longer available for this action."
                return nil
            }
            scheduleRefresh()
            return group
        } catch {
            alert = error.localizedDescription
            return nil
        }
    }

    func undoChange(_ group: ChangeGroup) async -> Bool {
        do {
            let undone = try await cache.undoChanges(group.ids)
            await reload()
            if !undone { alert = "The undo period has ended." }
            return undone
        } catch {
            alert = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func change(_ action: MailAction, thread id: ThreadID, until: Date? = nil) async -> Bool {
        do {
            guard try await cache.enqueue(action, thread: id, until: until) != nil else { return false }
            await reload()
            scheduleRefresh()
            return true
        } catch {
            alert = error.localizedDescription
            return false
        }
    }

    func setPinned(_ id: ThreadID, pinned: Bool) async {
        do {
            try await cache.setPinned(id, pinned: pinned)
            await reload()
        } catch { alert = error.localizedDescription }
    }

    func review(_ item: PendingChange, discard: Bool) async {
        do {
            guard !busy else { throw MailError.busy }
            if discard {
                try await cache.discardChange(item.change)
            } else {
                try await cache.markChange(item.id, error: nil)
            }
            await reload()
            scheduleRefresh()
        } catch { alert = error.localizedDescription }
    }

    func save(_ mail: OutgoingMail, send: Bool) async throws {
        try await cache.saveDraft(mail, send: send)
        await reload()
        if send { scheduleRefresh() }
    }

    func discardDraft(_ draft: LocalDraft) async {
        do {
            try await cache.discardDraft(draft.id)
            await reload()
        } catch { alert = error.localizedDescription }
    }

    func undoSend(_ draft: LocalDraft) async {
        do {
            if draft.status == .waiting {
                try await cache.cancelWaiting(draft.id)
            } else {
                try checkActive()
                let delivery: Delivery
                if let version = draft.queuedVersion {
                    delivery = try await service.changeDelivery(.undo, id: draft.id, version: version)
                } else {
                    delivery = try await service.undo(draft.id)
                }
                guard delivery.id == draft.id else { throw MailError.invalidResponse }
                try await cache.record([delivery])
            }
            await reload()
        } catch { alert = error.localizedDescription }
    }

    func attachment(_ descriptor: Attachment, message: String, in thread: ThreadID) async throws -> Data {
        let file = FileRequest(account: thread.account, message: message, id: descriptor.id)
        if let data = try await cache.file(file) { return data }
        try checkActive()
        let content = try await service.attachment(file)
        try checkActive()
        try await cache.saveFile(content, request: file, for: thread, descriptor: descriptor)
        await reload()
        return content
    }

    // Save one file at a time. A cancelled or interrupted download can resume
    // from the files already stored, including files from collapsed messages.
    func saveAttachments(in thread: MailThread) async throws {
        var unavailable: MailError?
        for item in state.missingFiles(in: thread) {
            try checkActive()
            do {
                _ = try await attachment(item.file, message: item.message, in: thread.id)
            } catch let error as MailError where error.needsAttention || error == .unavailableFile {
                unavailable = error
            }
        }
        if let unavailable { throw unavailable }
    }

    func configure(limit: Int, workOffline: Bool) async throws {
        try await cache.setOptions(limit: limit, workOffline: workOffline)
        await reload()
        updateListener()
        if !workOffline { scheduleRefresh() }
    }

    func clear(filesOnly: Bool) async throws {
        guard !busy else { throw MailError.busy }
        do {
            if filesOnly { try await cache.clearFiles() } else { try await cache.clearMail() }
        } catch {
            await reload()
            throw error
        }
        await reload()
    }
}
