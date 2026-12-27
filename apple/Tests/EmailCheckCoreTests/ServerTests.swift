#if os(macOS)
    import Foundation
    import Testing
    @testable import EmailCheckCore

    // Start the same handler the SvelteKit route calls. The fixture chooses a free
    // loopback port and supplies its own in-memory database and Google transport.
    @Test @MainActor
    func nativeAPIContract() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["bun", "--no-env-file", "scripts/native-preview.ts"]
        server.standardOutput = output
        server.currentDirectoryURL = root
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let data = output.fileHandleForReading.availableData
        let url = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(url.hasPrefix("http://127.0.0.1:"))
        let address = try ServerAddress(address: url, token: "preview")
        let connection = try await ServerAPI.connect(address)
        let api = ServerAPI(connection: connection)
        let disk = TemporaryCache()
        let cache = try MailCache(url: disk.url, serverId: api.serverId)
        let box = try await Mailbox(cache: cache, service: api)
        await box.refresh()
        #expect(box.connectionError == nil)
        #expect(box.state.info.accounts.count == 2)
        #expect(box.state.rows.count == 11)
        #expect(box.unreadUsefulCount == 4)
        #expect(box.state.library?.notes.first?.title == "Field guide")
        #expect(box.state.library?.contacts.first?.displayName == "Maya Chen")
        #expect(box.state.library?.events.first?.start != nil)
        let domains = try await box.searchDomains(account: "alex@example.org")
        #expect(domains.contains("example.net"))
        #expect(!domains.contains("studio.example.org"))
        #expect(try await box.searchDomains(account: nil).contains("studio.example.org"))
        let result = try await api.list(ListQuery(account: nil, folder: .all, search: "walnut"))
        #expect(result.threads.count == 1)
        #expect(try await cache.search("walnut", account: nil).first?.id == result.threads.first?.id)
        let firstStar = box.state.rows.values.first(where: \.starred)
        let cover = try #require(firstStar)
        let thread = try #require(try await cache.thread(cover.id))
        let latest = try #require(thread.messages.last)
        #expect(latest.actionItems.count == 1)
        // A second client changes mail, rules and drafts while the first has no poll timer.
        let scene = UUID()
        let lastSync = box.state.info.lastSync
        box.setLiveUpdates(true, scene: scene)
        try await waitForSync { box.state.info.lastSync != lastSync && !box.busy }
        let unstar = try #require(thread.change(.unstar))
        _ = try await api.change(unstar.change)
        try await waitForSync { box.state.rows[cover.id]?.starred == false && !box.busy }
        let otherDisk = TemporaryCache()
        let other = try await Mailbox(cache: MailCache(url: otherDisk.url, serverId: api.serverId), service: api)
        let rules = box.importanceRevision, drafts = box.draftListRevision
        try await checkImportance(other, thread: thread, latest: latest)
        try await waitForSync { box.importanceRevision > rules && !box.busy }
        #expect(box.draftListRevision == drafts)
        try await checkSharedDrafts(api: api, thread: thread, latest: latest)
        try await waitForSync { box.draftListRevision > drafts && !box.busy }
        box.setLiveUpdates(false, scene: scene)
        let wrong = ServerAPI(connection: Connection(address: address, serverId: "another-database"))
        await #expect(throws: MailError.wrongServer) {
            try await wrong.stateChanges { _ in Issue.record("Received an event from another database") }
        }
        try await checkOrganizer(box, api: api, thread: thread, latest: latest, cacheURL: disk.url)
        try await checkChat(api: api, thread: thread, latest: latest)
        let attachment = try #require(latest.attachments.first)
        let bytes = try await box.attachment(attachment, message: latest.id, in: thread.id)
        #expect(String(decoding: bytes, as: UTF8.self) == "Paper weight: 120 g/sq m.")
        let snooze = try #require(thread.change(.snooze, until: Date.now.addingTimeInterval(3600)))
        let snoozed = try #require(try await api.change(snooze.change))
        #expect(snoozed.wakeAt == snooze.change.wakeAt)
        #expect(snoozed.snoozedMessages == [latest.id])
        let cancel = try #require(snoozed.change(.unsnooze))
        let cancelled = try #require(try await api.change(cancel.change))
        #expect(cancelled.wakeAt == nil)
        #expect(cancelled.summary?.inbox == true)
        // Queue actions offline, close the mailbox and reconnect through the real server API.
        try await box.configure(limit: 100, workOffline: true)
        await box.setPinned(cover.id, pinned: true)
        await box.change(.archive, thread: cover.id)
        let reminder = PendingNewTodo(id: UUID(), item: Todo(
            id: 0, title: "Review shared sample", source: TodoSource(
                account: cover.id.account, key: cover.id.key, message: latest.id)))
        try await box.cache.queueNewTodo(reminder)
        try await box.cache.queueNewTodo(reminder)
        var reply = OutgoingMail(account: cover.id.account, message: latest, mode: .replyAll)
        reply.text = "Please use the blue cover."
        reply.files = [OutgoingFile(filename: "proof.txt", mimeType: "text/plain", data: Data("Notes".utf8))]
        try await box.save(reply, send: true)
        #expect(box.state.rows[cover.id]?.inbox == false)
        #expect(try await api.threads([cover.id]).first?.summary?.inbox == true)
        #expect(try await api.delivery([reply.id]).isEmpty)
        let restored = try MailCache(url: disk.url, serverId: api.serverId)
        try await restored.setOptions(limit: 100, workOffline: false)
        let replay = try await Mailbox(cache: restored, service: api)
        await replay.refresh()
        #expect(replay.state.pending.isEmpty)
        #expect(replay.state.newTodos.isEmpty)
        #expect(replay.state.library?.todos.filter { $0.title == reminder.item.title }.count == 1)
        #expect(replay.state.info.pinned.contains(cover.id))
        #expect(try await api.threads([cover.id]).first?.summary?.inbox == false)
        #expect(replay.unreadUsefulCount == 3)
        let queued = try #require(replay.state.drafts.first)
        #expect(queued.status == .queued)
        #expect(try await api.submit(reply).sendAt == queued.sendAt)
        #expect(try await api.delivery([reply.id]).first?.id == reply.id)
        await replay.undoSend(queued)
        #expect(replay.state.drafts.first?.status == .draft)
        #expect(try await api.delivery([reply.id]).first?.status == .draft)
        var forward = OutgoingMail(account: cover.id.account, message: latest, mode: .forward)
        forward.to = "reviewer@example.net"
        #expect(try await api.submit(forward).status == .queued)
        #expect(try await api.undo(forward.id).status == .draft)
        server.terminate()
        server.waitUntilExit()
        let offline = try await Mailbox(cache: MailCache(url: disk.url, serverId: api.serverId), service: api)
        await offline.refresh()
        #expect(offline.offline)
        #expect(try await offline.attachment(attachment, message: latest.id, in: thread.id) == bytes)
        #expect(try await offline.cache.search("woodcut", account: nil).first?.id == cover.id)
    }

    @MainActor
    private func checkImportance(_ box: Mailbox, thread: MailThread, latest: Message) async throws {
        #expect(latest.categoryConfidence == 1)
        #expect(latest.importanceConfidence == 1)
        #expect(latest.hasActionItem == true && latest.actionItemProbability == 1)
        #expect(latest.hasReminder == false && latest.reminderProbability == 0)
        let account = thread.id.account
        let source = TodoSource(account: account, key: thread.id.key, message: latest.id)
        let initial = try await box.importance(.list, account: account, source: source)
        let suggestions = try #require(initial.suggestions)
        #expect(initial.rules.isEmpty && suggestions.initialKind == .sender)
        let domain = ImportanceRule(kind: .domain, pattern: suggestions.pattern(for: .domain), importance: .useful)
        let result = try await box.importance(.save, account: account, source: source, rule: domain)
        let saved = try #require(result.rules.first)
        #expect(saved.id == result.matched && saved.importance == .useful)
        #expect(try await box.importance(.list, account: account).rules.count == 1)
        #expect(try await box.importance(.remove, account: account, rule: saved).rules.isEmpty)
        await #expect(throws: MailError.missingThread) {
            try await box.importance(.save, account: secondary, source: source, rule: domain)
        }
    }

    @MainActor
    private func checkChat(api: ServerAPI, thread: MailThread, latest: Message) async throws {
        let disk = TemporaryCache()
        let cache = try MailCache(url: disk.url, serverId: api.serverId)
        let box = try await Mailbox(cache: cache, service: api)
        let chat = EmailChat()
        let source = TodoSource(account: thread.id.account, key: thread.id.key, message: latest.id)
        chat.reset(account: source.account, context: .email(source, title: latest.subject))
        chat.question = "Draft a reply"
        chat.ask(in: box)
        try await waitForSync { !chat.busy }
        #expect(chat.issue == nil)
        let turn = try #require(chat.turns.first)
        #expect(turn.progress.count == 1 && turn.progress.first?.done == true)
        let citation = try #require(turn.result.sources.first)
        #expect(turn.result.target(citation.id, account: source.account) == source)
        try await waitForSync { box.state.info.lastSync != nil && !box.busy }
        try await box.openSource(source)
        #expect(try await cache.thread(source.thread)?.messages.last?.id == source.message)
        let id = try #require(turn.result.actions.first?.draftID)
        let editable = try await box.openSharedDraft(id, account: chat.account)
        #expect(editable.id == id && editable.source == latest.id && editable.mode == .reply)
        #expect(editable.text.contains("Thank you for sending this."))
        #expect(editable.html?.contains("<blockquote>") == true)
        #expect(try await api.openDraft(id, account: nil).status == .draft)
        try await box.discardSharedDraft(id, version: try #require(editable.version))
    }

    @MainActor
    private func checkSharedDrafts(api: ServerAPI, thread: MailThread, latest: Message) async throws {
        let disk = TemporaryCache()
        let cache = try MailCache(url: disk.url, serverId: api.serverId)
        let box = try await Mailbox(cache: cache, service: api)
        var draft = OutgoingMail(account: thread.id.account, message: latest, mode: .forward)
        draft.to = "tester@example.net"
        draft.text = "Keep the blue cover."
        draft.html = "<p>Keep the <b>blue</b> cover.</p>"
        let file = OutgoingFile(filename: "proof.txt", mimeType: "text/plain", data: Data("Proof".utf8))
        draft.files = [file]
        let saved = try await box.shareDraft(draft)
        #expect(saved.version == 1)
        #expect(saved.source == latest.id && saved.html == draft.html)
        #expect(saved.files?.count == 2)
        #expect(try await api.drafts(account: "alex@studio.example.org").isEmpty)
        let summary = try #require(try await box.serverDrafts(account: draft.account).first)
        #expect(summary.id == draft.id && summary.fileCount == 2)
        var opened = try await box.openSharedDraft(summary.id, account: summary.account)
        let original = try #require(opened.files?.first)
        try await box.configure(limit: 100, workOffline: true)
        await #expect(throws: MailError.offline) { try await box.serverDrafts(account: nil) }
        await #expect(throws: MailError.self) { try await box.draftFile(original, in: opened) }
        let proof = try #require(opened.files?.last)
        #expect(try await box.draftFile(proof, in: opened) == file.data)
        opened.html = "<p>Use the <i>blue</i> cover.</p>"
        opened.text = "Use the blue cover."
        try await box.save(opened, send: true)
        box.stop()
        let reopened = try MailCache(url: disk.url, serverId: api.serverId)
        try await reopened.setOptions(limit: 100, workOffline: false)
        let replay = try await Mailbox(cache: reopened, service: api)
        await replay.refresh()
        let queued = try #require(replay.state.drafts.first)
        #expect(queued.status == .queued)
        let server = try await api.openDraft(queued.id, account: nil)
        #expect(server.mail.html == opened.html && server.mail.text == opened.text)
        #expect(server.mail.files == saved.files && server.status == .queued)
        await replay.undoSend(queued)
        var afterUndo = try await replay.openSharedDraft(queued.id, account: nil)
        #expect(try await replay.draftFile(original, in: afterUndo).count == original.size)
        var concurrent = afterUndo
        concurrent.subject = "Another client's edit"
        let changed = try await api.saveDraft(concurrent, requestID: UUID())
        afterUndo.subject = "Keep this local edit"
        try await replay.save(afterUndo, send: true)
        try await waitForSync { replay.state.drafts.first?.error != nil && !replay.busy }
        #expect(replay.state.drafts.first?.mail.subject == afterUndo.subject)
        #expect(try await api.openDraft(queued.id, account: nil).mail == changed.mail)
        await #expect(throws: MailError.self) { try await replay.openSharedDraft(queued.id, account: nil) }
        let local = try #require(replay.state.drafts.first)
        await replay.discardDraft(local)
        let latest = try await replay.openSharedDraft(queued.id, account: nil)
        try await replay.discardSharedDraft(latest.id, version: try #require(latest.version))
        #expect(try await api.drafts(account: nil).isEmpty)
        #expect(replay.state.drafts.isEmpty)
    }

    @MainActor
    private func checkOrganizer(
        _ box: Mailbox, api: ServerAPI, thread: MailThread, latest: Message, cacheURL: URL
    ) async throws {
        let category = try #require(try await box.editOrganizer(.createCategory("Personal")))
        let original = try #require(box.state.library?.categories.first { $0.id == category })
        try await box.editOrganizer(.renameCategory(original, "Home"))
        let renamed = try #require(box.state.library?.categories.first { $0.id == category })
        #expect(renamed.name == "Home")

        let id = try #require(try await box.editOrganizer(.createNote(categoryId: category)))
        var note = try #require(box.state.library?.notes.first { $0.id == id })
        let first = note
        note.title = "On paper"
        note.body = "## New proof"
        try await box.editOrganizer(.updateNote(note))
        let updated = try #require(box.state.library?.notes.first { $0.id == id })
        #expect(updated.revision == 2)
        #expect(updated.body == note.body)
        #expect(try await box.cache.searchOrganizer("proof").notes.contains(id))
        do {
            try await box.editOrganizer(.updateNote(first))
            Issue.record("A stale editor overwrote a newer note")
        } catch MailError.server(let code, _) { #expect(code == 409) }

        let stale = OrganizerEditor(first)
        var pending = first
        pending.title = "Local version"
        stale.edit(pending, in: box)
        await stale.save(in: box)
        #expect(stale.conflict && stale.item.title == pending.title)
        await stale.loadLatest(in: box)
        #expect(!stale.needsAttention && stale.item == updated)
        var withSpace = updated
        withSpace.title = "Paper "
        stale.edit(withSpace, in: box)
        await stale.save(in: box)
        #expect(stale.item.title == "Paper " && stale.original.title == "Paper")
        #expect(!stale.dirty && stale.original.revision == 3)

        let source = TodoSource(account: thread.id.account, key: thread.id.key, message: latest.id)
        var todo = Todo.extracted(latest.actionItems[0], source: source)
        todo.categoryId = category
        todo.dueDate = "2030-12-12"
        todo.dueTime = "09:30"
        let requestID = UUID()
        let todoId = try #require(try await box.editOrganizer(.createTodo(todo), id: requestID))
        #expect(try await box.editOrganizer(.createTodo(todo), id: requestID) == todoId)
        let item = try #require(box.state.library?.todos.first { $0.id == todoId })
        #expect(item.source == source)
        var edited = item
        edited.completed = true
        edited.dueTime = nil
        edited.categoryId = nil
        try await box.editOrganizer(.updateTodo(original: item, edited: edited))
        let done = try #require(box.state.library?.todos.first { $0.id == todoId })
        #expect(
            done.completed && done.categoryId == nil && done.dueTime == nil && done.dueDate == todo.dueDate)
        try await box.editOrganizer(.reorderTodos(categoryId: nil, ids: [todoId]))
        try await box.editOrganizer(.deleteCategory(renamed))
        let restored = try MailCache(url: cacheURL, serverId: api.serverId)
        let saved = await restored.state.library
        #expect(saved?.notes.first { $0.id == id }?.categoryId == nil)
        #expect(saved?.todos.first { $0.id == todoId }?.completed == true)
        try await box.editOrganizer(.deleteNote(stale.original))
        try await box.editOrganizer(.deleteTodo(done))
        #expect(try await api.library().todos.contains { $0.id == todoId } == false)
        #expect(try await !box.cache.searchOrganizer("proof").notes.contains(id))

        let invitation = try #require(box.state.library?.invitations?.first)
        #expect(invitation.meetingLink == "https://meet.google.com/abc-defg-hij")
        let range = CalendarRange(.month, around: try #require(invitation.start))
        let events = try await box.calendarEvents(start: range.start, end: range.end)
        #expect(events.contains { $0.id == invitation.id })
        let remote = CalendarRange(.week, around: CalendarSpan.day.shift(.now, by: 90))
        #expect(box.state.library?.events.contains { $0.eventId == "next-issue" } == false)
        let later = try await box.calendarEvents(start: remote.start, end: remote.end)
        #expect(later.map(\.eventId) == ["next-issue"])
        #expect(CalendarSchedule.layout(events: later, days: remote.days).flatMap(\.timed).count == 1)
        let response = try await box.changeInvitation(invitation, action: .respond(.tentative))
        #expect(response.responseStatus == "tentative")
        #expect(response.meetingLink == invitation.meetingLink)
        #expect(box.state.library?.invitations?.isEmpty == true)
        #expect(box.state.library?.events.first?.responseStatus == "tentative")
        try await box.configure(limit: 100, workOffline: true)
        try await box.openSource(source)
        await #expect(throws: MailError.offline) {
            try await box.editOrganizer(.createNote(categoryId: nil))
        }
        await #expect(throws: MailError.offline) {
            try await box.changeInvitation(invitation, action: .respond(.declined))
        }
        try await box.configure(limit: 100, workOffline: false)
    }
#endif
