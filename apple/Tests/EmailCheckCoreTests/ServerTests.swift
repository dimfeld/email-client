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
        #expect(box.state.library?.notes.first?.title == "Field guide")
        #expect(box.state.library?.contacts.first?.displayName == "Maya Chen")
        #expect(box.state.library?.events.first?.start != nil)
        let result = try await api.list(ListQuery(account: nil, folder: .all, search: "walnut"))
        #expect(result.threads.count == 1)
        #expect(try await cache.search("walnut", account: nil).first?.id == result.threads.first?.id)
        let firstStar = box.state.rows.values.first(where: \.starred)
        let cover = try #require(firstStar)
        let thread = try #require(try await cache.thread(cover.id))
        let latest = try #require(thread.messages.last)
        #expect(latest.actionItems.count == 1)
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
        #expect(replay.state.info.pinned.contains(cover.id))
        #expect(try await api.threads([cover.id]).first?.summary?.inbox == false)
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
#endif
