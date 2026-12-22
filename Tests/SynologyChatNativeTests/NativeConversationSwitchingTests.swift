import SwiftUI
import XCTest
@testable import SynologyChatNative

/// A conversation opened before shows its messages without waiting for the server, which then corrects them.
@MainActor final class NativeConversationSwitchingTests: XCTestCase {
    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        return model
    }
    private func open(_ channel: Int64, in model: NativeChatPreviewModel) { model.selectConversation(channel); model.loadSelection() }
    private func server(_ count: Int = 50) -> SessionTestServer {
        let server = SessionTestServer()
        server.posts[23] = (1...count).reversed().map { SessionTestServer.post($0, in: 23) }
        server.posts[24] = (201...203).reversed().map { SessionTestServer.post($0, in: 24) }
        // Answers in pages, as the real server does.
        server.answers["SYNO.Chat.Post.list"] = { [weak server] fields in
            func number(_ name: String) -> Int? { Int(fields[name] ?? "") }
            let rows = (server?.posts[number("channel_id") ?? 0] ?? []).sorted { ($0["post_id"] as! Int) < ($1["post_id"] as! Int) }
            let before = number("prev_count") ?? 30, after = number("next_count") ?? 0
            guard let anchor = number("post_id") else { return ["posts": Array(rows.suffix(before).reversed())] }
            let earlier = rows.filter { ($0["post_id"] as! Int) <= anchor }.suffix(before + 1), later = rows.filter { ($0["post_id"] as! Int) > anchor }.prefix(after)
            return ["posts": Array((earlier + later).reversed())]
        }
        return server
    }

    func testMessagesAreThereBeforeTheServerAnswersAndAreThenCorrected() async throws {
        let server = server(), model = try await connected(server)
        open(23, in: model); await model.historyTask?.value
        XCTAssertEqual(model.posts.count, 30)
        open(24, in: model); await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), [201, 202, 203])
        // While the conversation was closed one message was edited, one was deleted and one was added.
        server.posts[23]!.removeAll { $0["post_id"] as? Int == 49 }
        server.posts[23] = server.posts[23]!.map { $0["post_id"] as? Int == 48 ? $0.merging(["message": "Edited"]) { $1 } : $0 }
        server.posts[23]!.insert(SessionTestServer.post(51, in: 23), at: 0)
        var held = true
        server.holds = { call, _ in held && call == "SYNO.Chat.Post.list" }
        open(23, in: model)
        XCTAssertEqual(model.posts.map(\.id), Array(21...50), "The kept messages are shown in the same step")
        XCTAssertTrue(model.canLoadOlder)
        held = false
        await model.historyTask?.value
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.last?.id, 51)
        XCTAssertFalse(model.posts.contains { $0.id == 49 }, "A message deleted meanwhile disappears")
        XCTAssertEqual(model.posts.first { $0.id == 48 }?.message, "Edited")
        XCTAssertTrue(model.posts.allSatisfy { $0.channel_id == 23 })
        XCTAssertTrue(model.canLoadOlder)
        XCTAssertFalse(model.isAtHistoryStart)
        await model.loadOlder()
        XCTAssertEqual(model.posts.first?.id, 1)
        XCTAssertEqual(Set(model.posts.map(\.id)).count, model.posts.count)
    }

    func testAShortConversationThatGrewCanStillLoadItsBeginning() async throws {
        let server = server(20), model = try await connected(server)
        open(23, in: model); await model.historyTask?.value
        XCTAssertTrue(model.isAtHistoryStart)
        open(24, in: model); await model.historyTask?.value
        server.posts[23] = (1...35).reversed().map { SessionTestServer.post($0, in: 23) }
        open(23, in: model)
        XCTAssertEqual(model.posts.count, 20)
        await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), Array(6...35))
        XCTAssertTrue(model.canLoadOlder, "Messages 1 to 5 are not on screen, so this is not the beginning")
        await model.loadOlder()
        XCTAssertEqual(model.posts.first?.id, 1)
    }

    func testUnreadConversationsAndOtherAccountsDoNotUseKeptMessages() async throws {
        let server = server(), model = try await connected(server)
        open(23, in: model); await model.historyTask?.value
        open(24, in: model); await model.historyTask?.value
        XCTAssertTrue(model.keepsRecentPage(23))
        model.channels = model.channels.map { channel in
            var value = channel; if value.id == 23 { value.unread = 2 }; return value
        }
        open(23, in: model)
        XCTAssertTrue(model.posts.isEmpty, "It opens at the first unread message instead")
        await model.historyTask?.value
        open(24, in: model); await model.historyTask?.value
        model.signOutLocally()
        XCTAssertFalse(model.keepsRecentPage(23))
        XCTAssertFalse(model.keepsRecentPage(24))
    }

    func testRestingOnAConversationReadsItOnceAndMarksNothingAsRead() async throws {
        let server = server(), model = try await connected(server)
        open(24, in: model); await model.historyTask?.value
        server.calls = []
        await model.prepareConversation(23)
        await model.prepareConversation(23)
        XCTAssertEqual(server.calls, ["SYNO.Chat.Post.list"])
        XCTAssertEqual(model.selection, 24)
        XCTAssertEqual(model.posts.map(\.id), [201, 202, 203])
        open(23, in: model)
        XCTAssertEqual(model.posts.map(\.id), Array(21...50))
        await model.historyTask?.value
        XCTAssertNil(model.error)
    }

    func testKeptMessagesStayReadableWhenTheServerCannotBeReached() async throws {
        let server = server(), model = try await connected(server)
        open(23, in: model); await model.historyTask?.value
        open(24, in: model); await model.historyTask?.value
        server.unreachable = true
        open(23, in: model); await model.historyTask?.value
        XCTAssertEqual(model.posts.count, 30)
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.refreshFailed)
    }

    /// With a server that needs 150 ms for each answer.
    func testTimeUntilMessagesAreShown() async throws {
        let server = server(), model = try await connected(server)
        var started: Date?
        server.holds = { call, _ in
            guard call == "SYNO.Chat.Post.list" else { return false }
            if started == nil { started = Date() }
            if Date().timeIntervalSince(started!) < 0.15 { return true }
            started = nil; return false
        }
        func time(_ channel: Int64) async throws -> Double {
            let start = Date()
            open(channel, in: model)
            while model.posts.first?.channel_id != channel { try await Task.sleep(nanoseconds: 1_000_000) }
            let shown = Date().timeIntervalSince(start) * 1000
            await model.historyTask?.value
            return shown
        }
        let first = try await time(23), second = try await time(24), again = try await time(23)
        print("SWITCH first \(Int(first)) ms, \(Int(second)) ms; again \(String(format: "%.1f", again)) ms")
        XCTAssertGreaterThan(first, 140)
        XCTAssertLessThan(again, 60)
    }
}
