import Foundation
import Testing

@testable import EmailCheckCore

@Test func validatesConnectionsAndDatabaseIdentity() throws {
    for location in [
        "http://mail.example.org", "file:///tmp/foo", "https://user:password@server/path",
        "https://server?a=b", "https://server#secret", "no address",
    ] {
        #expect(throws: MailError.invalidAddress) { try ServerAddress(address: location, token: "test") }
    }
    #expect(throws: MailError.invalidToken) { try ServerAddress(address: "https://server", token: "a\nb") }
    let address = try ServerAddress(address: " http://127.0.0.1:5199 ", token: " test ")
    #expect(address.token == "test")
    #expect(try ServerAddress(address: "https://host/mail", token: "test").url.path == "/mail")
    let disk = TemporaryCache()
    _ = try disk.open()
    #expect(throws: MailError.wrongServer) { try MailCache(url: disk.url, serverId: "new-instance") }
}

@Test func persistsReadStateAndFullTextAcrossLaunches() async throws {
    let disk = TemporaryCache()
    let first = try disk.open()
    let threads = [
        makeThread(), makeThread(account: secondary, labels: ["SENT"]), makeThread("other", labels: []),
    ]
    let manifest = makeManifest(threads)
    try await first.begin(manifest)
    try await first.accept(threads, requested: threads.map(\.id))
    try await first.finish(manifest, library: nil)
    let cache = try disk.open()
    let snapshot = await cache.state
    #expect(snapshot.info.lastSync != nil)
    #expect(snapshot.info.accounts.count == 2)
    #expect(snapshot.rows.count == 3)
    #expect(snapshot.list(account: nil, folder: .inbox).count == 1)
    #expect(snapshot.list(account: primary, folder: .important).count == 1)
    #expect(snapshot.list(account: secondary, folder: .sent).count == 1)
    #expect(snapshot.list(account: primary, folder: .category("action")).count == 1)
    #expect(try await cache.thread(threads[0].id)?.messages.first?.body == threads[0].messages.first?.body)
    #expect(try await cache.search("library", account: nil).count == 3)
    #expect(
        try await cache.search("meeting \"at the library\" from:example.org", account: primary).count == 2)
    #expect(try await cache.search("from:jo@news.example.org to:me@example.org", account: nil).count == 2)
    #expect(try await cache.search("from:wrongexample.org", account: nil).isEmpty)
    #expect(try await cache.search("in:archive", account: nil).first?.id.key == "other")
    #expect(try await cache.search("in:sent", account: nil).first?.id.account == secondary)
    #expect(try await cache.search("after:2026-01-01 before:2026-01-02", account: nil).count == 3)
    #expect(try await cache.search("before:2026-01-01", account: nil).isEmpty)
    #expect(try await cache.search("**", account: nil).isEmpty)
    await #expect(throws: MailError.invalidQuery) { try await cache.search("before:bad", account: nil) }
    await #expect(throws: MailError.invalidQuery) { try await cache.search("\"missing quote", account: nil) }
}

@Test func threadProjectionPreservesNewRepliesAndClassifiedMembers() async throws {
    var thread = makeThread()
    let original = try #require(thread.messages.first)
    var latest = makeThread("late", labels: ["SENT"]).messages[0]
    latest.category = nil
    thread.messages.append(latest)
    #expect(thread.summary?.category == "action")
    #expect(thread.summary?.important == true)
    #expect(thread.change(.star)?.change.messages == [latest.id])
    #expect(thread.change(.markRead)?.change.messages == [original.id])
    let trash = try #require(thread.change(.delete))
    let new = makeThread("third").messages[0]
    thread.messages.append(new)
    #expect(thread.applying([trash]).messages.map(\.id) == [new.id])
    let reply = OutgoingMail(account: primary, message: original, mode: .replyAll)
    #expect(reply.to == original.replyTo)
    #expect(reply.cc == original.replyCc)
    #expect(reply.subject == "Re: Meeting sample")
    #expect(OutgoingMail(account: primary, message: original, mode: .forward).text.contains(original.body))
}

@Test func persistsPendingChangesWithTheirProjectionAndRevertsDiscard() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    let thread = makeThread()
    try await cache.accept([thread], requested: [thread.id])
    try await cache.enqueue(.markRead, thread: thread.id)
    try await cache.enqueue(.archive, thread: thread.id)
    let restored = try disk.open()
    let state = await restored.state
    #expect(state.pending.map(\.change.action) == [.markRead, .archive])
    #expect(state.rows[thread.id]?.unread == false)
    #expect(try await restored.search("in:inbox", account: nil).isEmpty)
    #expect(try await restored.search("in:archive", account: nil).count == 1)
    try await restored.discardChange(state.pending[1].change)
    #expect(await restored.state.rows[thread.id]?.inbox == true)
    #expect(await restored.state.rows[thread.id]?.unread == false)
    try await restored.enqueue(.delete, thread: thread.id)
    #expect(try await restored.thread(thread.id) == nil)
    #expect(try await restored.search("library", account: nil).isEmpty)
    await #expect(throws: MailError.pendingWork) { try await restored.clearMail() }
    let pending = await restored.state.pending
    try await restored.discardChange(pending[1].change)
    #expect(try await restored.thread(thread.id)?.messages.count == 1)
}

@Test func undoableChangesSurviveRestartAndRestoreTheConversation() async throws {
    for action in [MailAction.archive, .delete] {
        let disk = TemporaryCache()
        let cache = try disk.open()
        let thread = makeThread()
        try await cache.accept([thread], requested: [thread.id])
        let item = try #require(await cache.enqueue(action, thread: thread.id, notBefore: Date().addingTimeInterval(60)))
        let reopened = try disk.open()
        #expect(await reopened.state.pending.first?.notBefore != nil)
        #expect(try await reopened.undoChange(item.id))
        #expect(await reopened.state.pending.isEmpty)
        #expect(await reopened.state.rows[thread.id]?.inbox == true)
        #expect(try await reopened.thread(thread.id)?.messages.count == 1)
        #expect(try await reopened.undoChange(item.id) == false)
    }
}

@Test func pageAndSearchUpdatesAreAtomic() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    let original = makeThread()
    let updated = makeThread(version: "2", body: "Revised text")
    let invalid = MailThread(id: ThreadID(account: primary, key: "empty"), version: "v", messages: [])
    try await cache.accept([original], requested: [original.id])
    await #expect(throws: MailError.invalidResponse) {
        try await cache.accept([updated, invalid], requested: [updated.id, invalid.id])
    }
    #expect(try await cache.search("library", account: nil).count == 1)
    #expect(try await cache.thread(original.id)?.version == "1")
    try await cache.accept([updated], requested: [updated.id])
    #expect(try await cache.search("library", account: nil).isEmpty)
    #expect(try await cache.search("revised", account: nil).count == 1)
    try await cache.accept([], requested: [original.id])
    #expect(try await cache.search("revised", account: nil).isEmpty)
    #expect(await cache.state.rows.isEmpty)
}

@Test func attachmentIsInvalidatedWhenItsParentChanges() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    var thread = makeThread()
    let request = FileRequest(account: primary, message: thread.messages[0].id, id: file.id)
    try await cache.accept([thread], requested: [thread.id])
    try await cache.saveFile(Data("hello".utf8), request: request, for: thread.id, descriptor: file)
    let reopened = try disk.open()
    #expect(try await reopened.file(request) == Data("hello".utf8))
    #expect(await reopened.state.fileBytes == 5)
    thread.messages[0].attachments = []
    try await reopened.accept([thread], requested: [thread.id])
    #expect(try await reopened.file(request) == nil)
    #expect(await reopened.state.fileBytes == 0)
    await #expect(throws: MailError.unavailableFile) {
        try await reopened.saveFile(Data(), request: request, for: thread.id, descriptor: file)
    }
}

@Test func pinnedThreadsTakePriorityOverOlderPagesAndSurviveRacingSync() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    let thread = makeThread()
    try await cache.accept([thread], requested: [thread.id])
    let extras = await cache.state.info.requestedExtras
    try await cache.setPinned(thread.id, pinned: true)
    let older = (0..<550).map { ThreadID(account: primary, key: "older-\($0)") }
    try await cache.remember(older + [thread.id])
    let info = await cache.state.info
    #expect(info.requestedExtras.count == 500)
    #expect(Set(info.requestedExtras).count == 500)
    #expect(info.requestedExtras.first == thread.id)
    try await cache.finish(makeManifest([]), library: nil, requestedExtras: extras)
    let restored = try disk.open()
    #expect(await restored.state.list(account: nil, folder: .pinned).first?.id == thread.id)
    #expect(await restored.state.list(account: secondary, folder: .pinned).isEmpty)
    try await restored.setPinned(thread.id, pinned: false)
    #expect(await restored.state.list(account: nil, folder: .pinned).isEmpty)
    #expect(try await restored.thread(thread.id) != nil)
    try await restored.setPinned(thread.id, pinned: true)
    try await restored.finish(makeManifest([]), library: nil)
    #expect(await restored.state.info.pinned.isEmpty)
    #expect(try await restored.thread(thread.id) == nil)
}

@Test func clearingTheCacheReclaimsSpaceAndPreservesDrafts() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    let thread = makeThread()
    let request = FileRequest(account: primary, message: thread.messages[0].id, id: file.id)
    try await cache.accept([thread], requested: [thread.id])
    try await cache.setPinned(thread.id, pinned: true)
    try await cache.saveFile(
        Data(repeating: 1, count: 2_000_000), request: request, for: thread.id, descriptor: file)
    try await cache.saveDraft(OutgoingMail(account: primary, to: secondary), send: false)
    try await cache.clearFiles()
    let files = try FileManager.default.contentsOfDirectory(
        at: disk.folder, includingPropertiesForKeys: [.fileSizeKey])
    let size = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    #expect(size < 500_000)
    #expect(try await cache.file(request) == nil)
    #expect(await cache.state.info.pinned == [thread.id])
    try await cache.saveFile(Data(), request: request, for: thread.id, descriptor: file)
    #expect(try await cache.file(request) == Data())
    try await cache.clearMail()
    let restored = try disk.open()
    #expect(await restored.state.info.pinned.isEmpty)
    #expect(await restored.state.info.extra.isEmpty)
    #expect(await restored.state.drafts.count == 1)
    #expect(await restored.state.rows.isEmpty)
    #expect(try await restored.search("meeting", account: nil).isEmpty)
}

@Test func delayedDeliveryResponseCannotRequeueAnUndoneDraft() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    let message = OutgoingMail(account: primary, to: secondary)
    try await cache.saveDraft(message, send: true)
    _ = try await cache.claim(message.id)
    let queued = Delivery(id: message.id, status: .queued, sendAt: 100)
    try await cache.record([queued])
    try await cache.record([Delivery(id: message.id, status: .draft, sendAt: nil)])
    try await cache.record([queued])
    let restored = try disk.open()
    #expect(await restored.state.drafts.first?.status == .draft)
}

@Test func snoozeAndCancellationRestoreOnlyTheirOriginalTargets() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    var thread = makeThread()
    thread.messages.append(makeThread("archived", labels: []).messages[0])
    let id = thread.id
    #expect(thread.change(.snooze, until: .distantPast) == nil)
    #expect(thread.change(.unsnooze) == nil)
    try await cache.accept([thread], requested: [id])
    let date = Date.now.addingTimeInterval(3600)
    try await cache.enqueue(.snooze, thread: id, until: date)
    let offline = try disk.open()
    #expect(await offline.state.list(account: nil, folder: .inbox).isEmpty)
    #expect(await offline.state.list(account: nil, folder: .snoozed).first?.id == id)
    let snoozed = try #require(try await offline.thread(id))
    #expect(snoozed.snoozedMessages == [thread.messages[0].id])
    #expect(snoozed.change(.snooze, until: date) == nil)
    thread.messages.append(makeThread("late").messages[0])
    try await offline.accept([thread], requested: [id])
    #expect(await offline.state.rows[id]?.inbox == true)
    try await offline.enqueue(.unsnooze, thread: id)
    let pending = await offline.state.pending
    #expect(pending.map(\.change.action) == [.snooze, .unsnooze])
    #expect(pending[0].change.wakeAt == pending[1].change.wakeAt)
    #expect(pending[1].change.messages == [thread.messages[0].id])
    let cancelled = try #require(try await offline.thread(id))
    #expect(cancelled.wakeAt == nil)
    #expect(cancelled.messages.map(\.labels) == thread.messages.map(\.labels))
}

@Test func outboxRetainsFileBytesAcrossCleanupEditsAndLostAcknowledgments() async throws {
    let disk = TemporaryCache()
    let original = try disk.open()
    let first = OutgoingFile(
        filename: "data.bin", mimeType: "application/octet-stream", data: Data([1, 254, 0, 3]))
    let second = OutgoingFile(filename: "hello.txt", mimeType: "text/plain", data: Data("hello".utf8))
    var mail = OutgoingMail(account: primary)
    mail.files = [first, second]
    #expect(!mail.isEmpty)
    mail.to = secondary
    try await original.saveDraft(mail, send: false)
    try await original.clearFiles()
    try await original.clearMail()
    let cache = try disk.open()
    var edited = try #require(await cache.state.drafts.first?.mail)
    #expect(edited.files?.count == 2)
    #expect(edited.files?.first?.data == nil)
    edited.files?.removeFirst()
    edited.subject = "Only one file"
    try await cache.saveDraft(edited, send: true)
    #expect(try await cache.claim(mail.id)?.files == [second])
    let reopened = try disk.open()
    #expect(try await reopened.claim(mail.id)?.files == [second])
    let db = try Database(url: disk.url)
    #expect(try db.query("SELECT count(*) FROM draft_files") { $0.number(0) }.first == 1)
    try await reopened.record([Delivery(id: mail.id, status: .sent, sendAt: nil)])
    #expect(try db.query("SELECT count(*) FROM draft_files") { $0.number(0) }.first == 0)
    #expect(await reopened.state.drafts.isEmpty)
    try await reopened.saveDraft(mail, send: false)
    try await reopened.discardDraft(mail.id)
    #expect(try db.query("SELECT count(*) FROM draft_files") { $0.number(0) }.first == 0)
    mail.to = ""
    try await reopened.saveDraft(mail, send: false)
    mail.files = nil
    try await reopened.saveDraft(mail, send: false)
    #expect(await reopened.state.drafts.isEmpty)
    #expect(try db.query("SELECT count(*) FROM draft_files") { $0.number(0) }.first == 0)
}

@Test func incompleteFileSelectionNeverEntersTheQueue() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    var mail = OutgoingMail(account: primary, to: secondary)
    let valid = OutgoingFile(filename: "a.txt", mimeType: "text/plain", data: Data("complete".utf8))
    var invalid = OutgoingFile(filename: "b.txt", mimeType: "text/plain", data: Data("missing".utf8))
    invalid.data = nil
    mail.files = [valid, invalid]
    await #expect(throws: MailError.missingUpload) { try await cache.saveDraft(mail, send: true) }
    #expect(await cache.state.drafts.isEmpty)
    let db = try Database(url: disk.url)
    #expect(try db.query("SELECT count(*) FROM draft_files") { $0.number(0) }.first == 0)
    mail.files = Array(repeating: valid, count: OutgoingFile.countLimit + 1)
    await #expect(throws: MailError.attachmentLimit) { try await cache.saveDraft(mail, send: true) }
}

@Test func sharedDraftSavesAndDeliveryKeepSeparateIdentitiesAcrossRestart() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    var draft = OutgoingMail(account: primary, to: secondary)
    draft.html = "<b>Draft</b>"
    draft.text = "Draft"
    draft.version = 7
    try await cache.acceptShared(SharedDraft(mail: draft, status: .draft, sendAt: nil))
    draft.subject = "Review"
    try await cache.saveDraft(draft, send: true)
    let original = try #require(await cache.state.drafts.first)
    let saveID = try #require(original.saveID)
    let queueID = try #require(original.queueID)
    #expect(saveID != queueID)
    #expect(try await cache.claim(draft.id) == draft)
    let saving = try disk.open()
    #expect(await saving.state.drafts.first?.saveID == saveID)
    draft.version = 8
    try await saving.acceptShared(SharedDraft(mail: draft, status: .draft, sendAt: nil), saving: saveID)
    let sending = try disk.open()
    let retry = try #require(await sending.state.drafts.first)
    #expect(retry.saveID == nil && retry.queueID == queueID)
    #expect(retry.status == .submitting && retry.mail.version == 8)
    #expect(try await sending.claim(draft.id) == draft)
    await #expect(throws: MailError.busy) { try await sending.saveDraft(draft, send: false) }
}
