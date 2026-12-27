import Foundation
import Testing

@testable import EmailCheckCore

@Test func selectingAllKeepsTheCursorOnTheCurrentConversation() throws {
    let rows = try ["first", "middle", "last"].map { try #require(makeThread($0).summary) }
    let ids = Set(rows.map(\.id))
    var selection = MailSelection()
    selection.toggle(rows[1])
    selection.select(ids, from: rows)
    #expect(selection.ids == ids)
    #expect(selection.cursor == rows[1].id)
    selection.select([], from: rows)
    #expect(selection.count == 0 && !selection.active && selection.cursor == nil)
    selection.toggle(rows[1])
    selection.move(1, in: rows.map(\.id))
    #expect(selection.cursor == rows[2].id)
    selection.select(ids, from: Array(rows.dropLast()))
    #expect(selection.cursor == rows[0].id)
    selection.prune(to: [rows[2].id])
    #expect(selection.count == 0 && !selection.active && selection.cursor == nil)
}

@Test func selectionKeepsTheFirstSnapshotAndRestrictsBulkActionsToTheVisibleAccount() throws {
    var first = makeThread()
    let second = makeThread(account: secondary)
    let sent = makeThread("sent", labels: ["SENT"]).messages[0]
    first.messages.append(sent)
    let ids = [first.id, second.id]
    let combined = ListQuery(account: nil, folder: .important)
    var selection = MailSelection()
    selection.toggle(try #require(first.summary))
    #expect(selection.active && selection.ids == [first.id])
    selection.move(-1, in: ids)
    #expect(selection.cursor == first.id)
    selection.move(1, in: ids)
    #expect(selection.cursor == second.id)
    first.messages.append(makeThread("arrived").messages[0])
    selection.select(Set(ids), from: [first, second].compactMap(\.summary))
    #expect(selection.count == 2)
    #expect(
        selection.targets(.archive, query: combined, visible: ids).map(\.messages)
            == [["message-sample"], ["message-sample"]])
    let trash = selection.targets(.delete, query: combined, visible: ids)
    #expect(trash[0].messages == ["message-sample", sent.id])
    #expect(selection.targets(.star, query: combined, visible: ids).isEmpty)
    #expect(selection.targets(.delete, query: combined, visible: [first.id]).count == 1)
    for query in [
        ListQuery(account: primary, folder: .inbox, search: "meeting"),
        ListQuery(account: primary, folder: .sent),
        ListQuery(account: primary, folder: .pinned),
        ListQuery(account: primary, folder: .all),
    ] {
        #expect(selection.targets(.archive, query: query, visible: ids).isEmpty)
        #expect(selection.targets(.delete, query: query, visible: ids).map(\.thread) == [first.id])
    }
    selection.prune(to: [first.id])
    #expect(selection.ids == [first.id])
    #expect(selection.cursor == first.id)
    selection.toggle(try #require(first.summary))
    #expect(selection.count == 0 && !selection.active && selection.cursor == nil)
    selection.toggle(try #require(first.summary))
    #expect(selection.targets(.delete, query: combined, visible: ids).first?.messages.count == 3)
    selection.clear()
    #expect(!selection.active && selection.cursor == nil && selection.ids.isEmpty)
}

@Test @MainActor
func offlineBulkUndoPreservesOtherChangesAndRepliesBeforeAndAfterEnqueue() async throws {
    for action in [MailAction.archive, .delete] {
        let disk = TemporaryCache()
        let cache = try disk.open()
        var first = makeThread()
        let second = makeThread(account: secondary)
        first.messages.append(makeThread("old", labels: []).messages[0])
        let ids = [first.id, second.id]
        let service = FixtureService([first, second])
        try await cache.setOptions(limit: 100, workOffline: true)
        try await cache.accept([first, second], requested: ids)
        try await cache.enqueue(.markRead, thread: first.id)
        var picks = MailSelection()
        picks.select(Set(ids), from: await cache.state.list(account: nil, folder: .inbox))
        first.messages[1].labels.insert("INBOX")
        first.messages.append(makeThread("during").messages[0])
        try await cache.accept([first], requested: [first.id])
        let box = try await Mailbox(cache: cache, service: service)
        let targets = picks.targets(action, query: ListQuery(account: nil, folder: .inbox), visible: ids)
        let group = try #require(await box.undoableChanges(action, targets: targets))
        #expect(group.count == 2 && group.ids.count == 2)
        #expect(
            box.state.pending[1].change.messages
                == (action == .archive
                    ? ["message-sample"] : ["message-sample", "message-old"]))
        #expect(box.state.pending[2].change.thread == second.id)
        #expect(box.state.pending[2].notBefore == group.deadline)
        #expect(box.state.rows[second.id]?.inbox != true)
        #expect(box.state.rows[first.id]?.inbox == true)
        #expect(await service.changes.isEmpty)
        first.messages.append(makeThread("later").messages[0])
        try await cache.accept([first], requested: [first.id])
        let reopened = try disk.open()
        let projected = try #require(try await reopened.thread(first.id))
        #expect(projected.messages.suffix(2).map(\.id) == ["message-during", "message-later"])
        #expect(projected.messages.suffix(2).allSatisfy { $0.labels.contains("INBOX") })
        #expect(try await reopened.undoChanges(group.ids.union([UUID()])) == false)
        #expect(await reopened.state.pending.count == 3)
        let restored = try await Mailbox(cache: reopened, service: service)
        #expect(await restored.undoChange(group))
        #expect(restored.state.pending.map(\.change.action) == [.markRead])
        #expect(try await reopened.thread(first.id)?.messages.first?.labels == ["INBOX"])
        #expect(try await reopened.thread(first.id)?.messages.count == 4)
        #expect(try await reopened.search("in:inbox", account: nil).count == 2)
        #expect(try await reopened.undoChanges(group.ids) == false)
    }
}

@Test @MainActor
func bulkRetryOnlyReplaysTheRejectedThread() async throws {
    let disk = TemporaryCache()
    let threads = [makeThread(), makeThread(account: secondary), makeThread("ok")]
    let order = threads.map(\.id)
    let service = FixtureService(threads)
    let cache = try disk.open()
    try await cache.accept(threads, requested: order)
    var picks = MailSelection()
    picks.select(Set(order), from: threads.compactMap(\.summary))
    let targets = picks.targets(.delete, query: ListQuery(account: nil, folder: .all), visible: order)
    let changes = try await cache.enqueueBulk(.delete, targets: targets, notBefore: .distantPast)
    #expect(changes.count == 3)
    #expect(try await cache.undoChanges(Set(changes.map(\.id))) == false)
    await service.rejectChange(to: order[1])
    let box = try await Mailbox(cache: cache, service: service)
    await box.refresh()
    #expect(await service.changes.map(\.thread) == [order[0], order[2]])
    #expect(box.state.pending.map(\.id) == [changes[1].id])
    #expect(box.state.pending.first?.error == "Review this thread.")
    await service.rejectChange(to: nil)
    await box.review(changes[1], discard: false)
    try await waitForSync { box.state.pending.isEmpty && !box.busy }
    #expect(await service.changes.map(\.id) == [changes[0].id, changes[2].id, changes[1].id])
}

@Test func legacySummaryAndClassificationWorkWithoutAServer() async throws {
    let disk = TemporaryCache()
    let thread = makeThread()
    let cache = try disk.open()
    try await cache.accept([thread], requested: [thread.id])
    try await cache.enqueue(.archive, thread: thread.id)
    let db = try Database(url: disk.url)
    try db.run("UPDATE threads SET summary = CAST(json_remove(CAST(summary AS TEXT), '$.targets') AS BLOB)")
    let upgraded = try disk.open()
    let row = try #require(await upgraded.state.rows[thread.id])
    #expect(row.targets?.all == ["message-sample"])
    #expect(row.targets?.inbox.isEmpty == true)
    let saved = try #require(try await upgraded.thread(thread.id)?.messages.first)
    #expect(saved.hasActionItem == nil && saved.reminderProbability == nil)
    #expect(Message.probability(nil) == nil)
    #expect(Message.probability(-0.1, answer: false) == nil)
    #expect(Message.probability(0, answer: false)?.hasPrefix("No (") == true)
    #expect(Message.probability(1, answer: true)?.hasPrefix("Yes (") == true)
}
