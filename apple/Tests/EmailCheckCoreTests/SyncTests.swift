import Foundation
import Testing

@testable import EmailCheckCore

@MainActor
func waitForSync(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while !(await condition()) {
        if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
struct SyncTests {
    @Test(arguments: [true, false])
    func openingMailKeepsItAvailableAfterAnOlderRefresh(saved: Bool) async throws {
        let disk = TemporaryCache()
        let thread = makeThread()
        let cache = try disk.open()
        if saved { try await cache.accept([thread], requested: [thread.id]) }
        let box = try await Mailbox(cache: cache, service: FixtureService([thread]))
        let source = TodoSource(account: thread.id.account, key: thread.id.key, message: thread.messages[0].id)

        // This refresh started before the user opened the email.
        let manifest = makeManifest([])
        let requestedExtras = box.state.info.requestedExtras
        try await box.openSource(source)
        try await cache.finish(manifest, library: nil, requestedExtras: requestedExtras)
        await box.reload()

        #expect(box.state.rows[thread.id] != nil)
        #expect(try await cache.thread(thread.id)?.messages.first?.id == source.message)
    }

    @Test func oneListenerCoalescesChangesAndRecoversAfterDisconnect() async throws {
        let disk = TemporaryCache()
        let thread = makeThread()
        let service = FixtureService([thread])
        let box = try await Mailbox(cache: disk.open(), service: service)
        defer { box.stop() }
        let first = UUID(), second = UUID()
        box.setLiveUpdates(true, scene: first)
        box.setLiveUpdates(true, scene: second)
        try await waitForSync { box.state.info.lastSync != nil && !box.busy }
        #expect(await service.connections == 1)
        #expect(box.draftListRevision == 1 && box.importanceRevision == 1)
        box.setLiveUpdates(false, scene: first)
        await service.setThreads([makeThread(version: "2")])
        for _ in 0..<20 { await service.notify(["mail", "contacts"]) }
        try await waitForSync { box.state.rows[thread.id]?.version == "2" && !box.busy }
        #expect(await service.manifests == 2)
        #expect(await service.libraryCalls == 1)
        #expect(box.draftListRevision == 1 && box.importanceRevision == 1)
        await service.notify(["mail"])
        await service.notify(["accounts"])
        try await waitForSync { box.importanceRevision == 2 && !box.busy }
        #expect(box.draftListRevision == 1)
        await service.notify(["drafts"])
        try await waitForSync { box.draftListRevision == 2 && !box.busy }
        #expect(box.importanceRevision == 2)
        #expect(await service.manifests == 4)
        await service.dropStream()
        try await waitForSync { await service.eventsSink == nil }
        await service.setThreads([makeThread(version: "3")])
        try await waitForSync { box.state.rows[thread.id]?.version == "3" && !box.busy }
        #expect(await service.connections == 2)
        #expect(box.draftListRevision == 3 && box.importanceRevision == 3)
        try await box.configure(limit: 100, workOffline: true)
        try await waitForSync { await service.eventsSink == nil }
        await service.setThreads([])
        await service.notify(["mail"])
        await box.refresh()
        #expect(box.state.rows.count == 1)
        try await box.configure(limit: 100, workOffline: false)
        try await waitForSync { await service.eventsSink != nil && box.state.rows.isEmpty }
        box.setLiveUpdates(false, scene: second)
        try await waitForSync { await service.eventsSink == nil }
        box.setLiveUpdates(true, scene: first)
        try await waitForSync { await service.eventsSink != nil }
        box.stop()
        try await waitForSync { await service.eventsSink == nil }
    }

    @Test func delayedChangesWaitForUndoAndThenSync() async throws {
        let disk = TemporaryCache()
        let thread = makeThread()
        let service = FixtureService([thread])
        let cache = try disk.open()
        try await cache.accept([thread], requested: [thread.id])
        let item = try #require(await cache.enqueue(.delete, thread: thread.id, notBefore: Date().addingTimeInterval(0.5)))
        let box = try await Mailbox(cache: cache, service: service)
        await box.refresh()
        #expect(await service.changes.isEmpty)
        #expect(box.state.rows[thread.id] == nil)
        try await Task.sleep(for: .seconds(0.8))
        #expect(await service.changes.map(\.action) == [.delete])
        #expect(try await cache.undoChange(item.id) == false)
        box.stop()
    }

    @Test func refreshFetchesOnlyChangedBodiesAndPrunesDeletedRows() async throws {
        let disk = TemporaryCache()
        let thread = makeThread()
        let other = makeThread("other")
        let service = FixtureService([thread, other])
        let box = try await Mailbox(cache: disk.open(), service: service)
        await box.refresh()
        await box.refresh()
        #expect(box.connectionError == nil)
        #expect(box.state.rows.count == 2)
        #expect(await service.pages == 1)
        #expect(await service.libraryCalls == 1)
        let changed = makeThread(version: "2", labels: ["STARRED"], body: "Changed body")
        await service.setThreads([changed])
        await box.refresh()
        #expect(await service.pages == 2)
        #expect(box.state.rows.count == 1)
        #expect(box.state.rows[thread.id]?.starred == true)
        #expect(try await box.cache.search("changed", account: nil).count == 1)
        #expect(try await box.cache.thread(other.id) == nil)
    }

    @Test func failedPageKeepsOldMailAndResumesFromSavedPage() async throws {
        let disk = TemporaryCache()
        let old = makeThread("old")
        let service = FixtureService([old])
        let first = try await Mailbox(cache: disk.open(), service: service)
        await first.refresh()
        let before = first.state.info.lastSync
        await service.setThreads((1...35).map { makeThread("thread-\($0)") })
        await service.fail(page: 3)
        await first.refresh()
        #expect(first.connectionError != nil)
        #expect(first.state.info.lastSync == before)
        #expect(first.state.rows.count == 26)
        #expect(first.state.rows[old.id] != nil)
        let second = try await Mailbox(cache: disk.open(), service: service)
        await second.refresh()
        #expect(second.connectionError == nil)
        #expect(await service.pages == 4)
        #expect(second.state.rows.count == 35)
        #expect(second.state.rows[old.id] == nil)
    }

    @Test func attachmentAndMailWorkOfflineAfterRestart() async throws {
        let disk = TemporaryCache()
        let thread = makeThread()
        let service = FixtureService([thread])
        let box = try await Mailbox(cache: disk.open(), service: service)
        await box.refresh()
        let data = try await box.attachment(file, message: thread.messages[0].id, in: thread.id)
        try await box.configure(limit: 500, workOffline: true)
        await box.change(.archive, thread: thread.id)
        await box.change(.star, thread: thread.id)
        await service.goOffline(true)
        let reopened = try await Mailbox(cache: disk.open(), service: service)
        await reopened.refresh()
        #expect(reopened.state.info.limit == 500)
        #expect(reopened.state.info.workOffline)
        #expect(reopened.state.rows[thread.id]?.starred == true)
        #expect(reopened.state.rows[thread.id]?.inbox == false)
        #expect(reopened.state.pending.count == 2)
        #expect(try await reopened.attachment(file, message: thread.messages[0].id, in: thread.id) == data)
        #expect(await service.fileCalls == 1)
        #expect(await service.changes.isEmpty)
        try await reopened.cache.setOptions(limit: 500, workOffline: false)
        await service.goOffline(false)
        var withReply = thread
        withReply.messages.append(makeThread("reply").messages[0])
        await service.setThreads([withReply])
        let connected = try await Mailbox(cache: disk.open(), service: service)
        await connected.refresh()
        #expect(connected.state.pending.isEmpty)
        #expect(connected.state.rows[thread.id]?.inbox == true)
        #expect(connected.state.rows[thread.id]?.starred == true)
        #expect(await service.changes.map(\.action) == [.archive, .star])
    }

    @Test func pinnedFileDownloadsResumeAcrossMessagesAndRestarts() async throws {
        let disk = TemporaryCache()
        var thread = makeThread()
        var reply = makeThread("reply").messages[0]
        let next = Attachment(id: 42, filename: "next.txt", size: 5, mimeType: "text/plain")
        reply.attachments = [next]
        thread.messages.append(reply)
        let service = FixtureService([thread])
        let box = try await Mailbox(cache: disk.open(), service: service)
        await box.refresh()
        await box.setPinned(thread.id, pinned: true)
        #expect(box.state.missingFiles(in: thread).count == 2)
        #expect(await service.fileCalls == 0)
        await service.interruptDownload(at: next.id)
        await #expect(throws: URLError.self) { try await box.saveAttachments(in: thread) }
        #expect(box.state.missingFiles(in: thread).map(\.file) == [next])
        let reopened = try await Mailbox(cache: disk.open(), service: service)
        #expect(reopened.state.missingFiles(in: thread).map(\.message) == [reply.id])
        try await reopened.configure(limit: 100, workOffline: true)
        await #expect(throws: MailError.offline) { try await reopened.saveAttachments(in: thread) }
        await service.interruptDownload(at: nil)
        try await reopened.configure(limit: 100, workOffline: false)
        try await reopened.saveAttachments(in: thread)
        #expect(reopened.state.missingFiles(in: thread).isEmpty)
        #expect(reopened.state.fileBytes == 10)
        #expect(await service.fileCalls == 3)
        await service.goOffline(true)
        #expect(try await reopened.attachment(next, message: reply.id, in: thread.id) == Data("hello".utf8))
    }

    @Test func rejectedChangeBlocksOnlyItsThread() async throws {
        let disk = TemporaryCache()
        let first = makeThread()
        let second = makeThread("second")
        let service = FixtureService([first, second])
        let cache = try disk.open()
        try await cache.accept([first, second], requested: [first.id, second.id])
        try await cache.enqueue(.archive, thread: first.id)
        try await cache.enqueue(.star, thread: first.id)
        try await cache.enqueue(.star, thread: second.id)
        await service.rejectChange(to: first.id)
        let box = try await Mailbox(cache: cache, service: service)
        await box.refresh()
        #expect(box.state.pending.count == 2)
        #expect(box.state.pending.first?.error == "Review this thread.")
        #expect(await service.changes.map(\.thread) == [second.id])
        #expect(box.state.rows[first.id]?.inbox == false)
        #expect(box.state.rows[first.id]?.starred == true)
        #expect(box.state.rows[second.id]?.starred == true)
        await service.rejectChange(to: nil)
        try await cache.markChange(box.state.pending[0].id, error: nil)
        let retried = try await Mailbox(cache: cache, service: service)
        await retried.refresh()
        #expect(retried.state.pending.isEmpty)
        #expect(await service.changes.map(\.action) == [.star, .archive, .star])
    }

    @Test func draftsSurviveClearingMailAndCanBeCancelledBeforeSubmission() async throws {
        let disk = TemporaryCache()
        let service = FixtureService([])
        let cache = try disk.open()
        let outgoing = OutgoingMail(account: primary, to: secondary)
        try await cache.saveDraft(outgoing, send: true)
        try await cache.clearMail()
        let box = try await Mailbox(cache: disk.open(), service: service)
        let draft = try #require(box.state.drafts.first)
        #expect(draft.status == .waiting)
        await box.undoSend(draft)
        await box.refresh()
        #expect(box.state.drafts.first?.status == .editing)
        #expect(await service.submissions.isEmpty)
        await box.discardDraft(draft)
        #expect(box.state.drafts.isEmpty)
    }

    @Test func lostSendResponseKeepsTheSameIdAndPreventsEditingUntilConfirmed() async throws {
        let disk = TemporaryCache()
        let service = FixtureService([])
        let cache = try disk.open()
        let outgoing = OutgoingMail(account: primary, to: secondary)
        try await cache.saveDraft(outgoing, send: true)
        await service.loseResponse()
        let box = try await Mailbox(cache: cache, service: service)
        await box.refresh()
        #expect(box.offline)
        #expect(box.state.drafts.first?.status == .submitting)
        do {
            try await cache.saveDraft(outgoing, send: false)
            Issue.record("A submission in progress must be read-only.")
        } catch { #expect(error as? MailError == .busy) }
        let relaunched = try await Mailbox(cache: disk.open(), service: service)
        await relaunched.refresh()
        #expect(relaunched.state.drafts.first?.status == .queued)
        #expect(await service.submissions == [outgoing.id, outgoing.id])
        await relaunched.refresh()
        #expect(relaunched.state.drafts.isEmpty)
        #expect(await service.submissions.count == 2)
    }
}

@Test @MainActor func pinKeepsAnOlderThreadAndItsFileUntilServerDeletion() async throws {
    let disk = TemporaryCache()
    let old = makeThread()
    let new = makeThread("new")
    let service = FixtureService([old])
    let box = try await Mailbox(cache: disk.open(), service: service)
    await box.refresh()
    _ = try await box.attachment(file, message: old.messages[0].id, in: old.id)
    await box.setPinned(old.id, pinned: true)
    try await box.cache.setOptions(limit: 1, workOffline: false)
    let reopened = try await Mailbox(cache: disk.open(), service: service)
    await service.setThreads([new, old])
    await reopened.refresh()
    #expect(reopened.state.rows.count == 2)
    #expect(reopened.state.list(account: nil, folder: .pinned).first?.id == old.id)
    #expect(reopened.state.fileBytes == 5)
    await service.setThreads([new])
    await reopened.refresh()
    #expect(reopened.state.rows.count == 1)
    #expect(reopened.state.info.pinned.isEmpty)
    #expect(reopened.state.fileBytes == 0)
}
