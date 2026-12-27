import Foundation
import Testing

@testable import EmailCheckCore

@MainActor
struct ChatTests {
    @Test func chatRetainsOnlyFinishedTurnsAndAccountScopedLinks() async throws {
        let disk = TemporaryCache()
        let service = FixtureService([])
        let box = try await Mailbox(cache: disk.open(), service: service)
        let chat = EmailChat()
        let target = TodoSource(account: primary, key: "thread", message: "id")
        let context = ChatContext.email(target, title: "Budget")
        chat.reset(account: primary, context: context)
        chat.question = "  When? "
        chat.ask(in: box)
        try await waitForSync { await service.chatSink != nil }
        let first = try #require(await service.chatRequests.first)
        #expect(first.currentMessage == target && first.account == primary)
        #expect(first.currentItem == nil && first.messages == [ChatMessage(role: .user, content: "When?")])
        await service.emit(.progress(ChatProgress(id: "q", text: "Reading", done: false)))
        await service.emit(.progress(ChatProgress(id: "q", text: "Read", done: true)))
        await service.emit(.text("Fr"))
        await service.emit(.text("Friday"))
        try await waitForSync { chat.partial == "Friday" }
        #expect(chat.busy && chat.progress.count == 1 && chat.progress.first?.done == true)
        let answer = ChatAnswer(
            answer: "Friday [7]", sources: [], actions: [],
            references: [ChatReference(id: 7, target: target)])
        await service.emit(.answer(answer))
        await service.finishChat()
        try await waitForSync { await service.chatSink == nil && !chat.busy }
        #expect(chat.turns.count == 1 && chat.turns.first?.progress.count == 1)
        #expect(answer.target(7, account: primary) == target)
        #expect(answer.target(7, account: secondary) == nil)
        #expect(answer.target(8, account: nil) == nil)
        chat.question = "Which week?"
        chat.ask(in: box)
        try await waitForSync { await service.chatSink != nil }
        let next = try #require(await service.chatRequests.last)
        #expect(next.messages.map(\.content) == ["When?", "Friday [7]", "Which week?"])
        #expect(next.currentMessage == target)
        await service.emit(.text("Partial"))
        try await waitForSync { chat.partial == "Partial" }
        chat.stop()
        try await waitForSync { await service.chatSink == nil }
        #expect(chat.partial.isEmpty && chat.turns.count == 1 && !chat.busy)
        #expect(chat.question == "Which week?")
        chat.reset(account: secondary, context: context)
        #expect(chat.turns.isEmpty && chat.context == nil && chat.issue == nil)
    }

    @Test func chatRequiresAConnectionAndRestoresTheQuestionAfterFailure() async throws {
        let disk = TemporaryCache()
        let service = FixtureService([])
        let box = try await Mailbox(cache: disk.open(), service: service)
        let chat = EmailChat()
        let item = ChatItem(kind: .note, id: 12)
        chat.reset(account: nil, context: .item(item, title: "Note"))
        try await box.configure(limit: 100, workOffline: true)
        chat.question = "Outline this"
        chat.ask(in: box)
        #expect(!chat.busy && chat.issue != nil)
        #expect(await service.chatRequests.isEmpty)
        try await box.configure(limit: 100, workOffline: false)
        chat.ask(in: box)
        try await waitForSync { await service.chatSink != nil }
        #expect(await service.chatRequests.first?.currentItem == item)
        await service.emit(.error("Try later"))
        await service.finishChat()
        try await waitForSync { await service.chatSink == nil && !chat.busy }
        #expect(chat.issue == "Try later" && chat.question == "Outline this")
        chat.ask(in: box)
        try await waitForSync { await service.chatSink != nil }
        await service.finishChat()
        try await waitForSync { !chat.busy }
        #expect(chat.turns.isEmpty && chat.issue?.contains("ended early") == true)
    }
}
