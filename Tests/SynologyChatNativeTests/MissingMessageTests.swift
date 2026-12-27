import XCTest
@testable import SynologyChatNative

/// The server refuses every read that names a deleted message, also as the place to read around. Nothing on screen may stop at it.
@MainActor final class MissingMessageTests: XCTestCase {
    private let server = SessionTestServer()

    private func remove(_ ids: Int...) {
        server.gone.formUnion(ids)
        for channel in server.posts.keys { server.posts[channel]?.removeAll { ids.contains($0["post_id"] as! Int) } }
    }
    private func page(_ fields: [String: String]) -> [String: Any]? {
        let channel = Int(fields["channel_id"] ?? "") ?? 0, thread = Int(fields["thread_id"] ?? "") ?? 0
        func id(_ row: [String: Any]) -> Int { row["post_id"] as! Int }
        let rows = (server.posts[channel] ?? []).filter { ($0["thread_id"] as? Int ?? 0) == thread }.sorted { id($0) < id($1) }
        let before = Int(fields["prev_count"] ?? "") ?? 30, after = Int(fields["next_count"] ?? "") ?? 0
        guard let anchor = fields["post_id"].flatMap(Int.init) else { return ["posts": Array(rows.suffix(before))] }
        return ["posts": Array(rows.filter { id($0) < anchor }.suffix(before)) + rows.filter { id($0) == anchor } + Array(rows.filter { id($0) > anchor }.prefix(after))]
    }
    private func start(draftStore: NativeDraftStore? = nil, messages: ClosedRange<Int> = 1...90) async throws -> NativeChatPreviewModel {
        if server.posts.isEmpty { server.posts[23] = messages.map { SessionTestServer.post($0, in: 23) } }
        server.answers["SYNO.Chat.Post.list"] = { [weak self] in self?.page($0) }
        server.extraAPIs = ["SYNO.Chat.Admin.Setting"]
        server.answers["SYNO.Chat.Admin.Setting.get"] = { _ in
            ["allow_edit_message": true, "allow_edit_message_time_within_min": 0, "file_size_limit": 0, "hide_post_url_preview": false]
        }
        let model = server.model(draftStore: draftStore)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func refresh(_ model: NativeChatPreviewModel) async { model.refreshMessages(); await model.historyTask?.value }

    func testAReplyWhoseThreadWasDeletedIsOfferedAgainAfterARestart() async throws {
        let store = NativeDraftStore(), before = try await start(draftStore: store), scope = try XCTUnwrap(before.notificationRouting.activeScope)
        await before.openThread(try XCTUnwrap(before.posts.first { $0.id == 88 }))
        before.replyDraft = "half a reply"
        try await server.wait("saved") { (try? store.activate(scope: scope))?.map(\.text) == ["half a reply"] }
        before.prepareForTermination()
        remove(88)
        let model = try await start(draftStore: store)
        try await server.wait("offered") { model.recoveredThreadEdit != nil }
        XCTAssertEqual(model.recoveredThreadEdit?.text, "half a reply")
        XCTAssertNil(model.error)
    }
    func testAnOpenThreadDeletedDuringARefreshGivesTheReplyBack() async throws {
        let model = try await start()
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 88 }))
        model.replyDraft = "half a reply"
        remove(88)
        await refresh(model)
        XCTAssertNil(model.threadRoot)
        XCTAssertFalse(model.posts.contains { $0.id == 88 })
        XCTAssertEqual(model.recoveredThreadEdit?.text, "half a reply")
    }
    func testARefreshGoesOnWhenTheMessageAtTheReadersPlaceIsGone() async throws {
        let model = try await start()
        model.noteTimelineViewport(postID: 70, atBottom: false, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        remove(70, 71, 72)
        server.posts[23]?.append(SessionTestServer.post(91, in: 23))
        await refresh(model)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id), (55...91).filter { ![70, 71, 72].contains($0) }.map(Int64.init))
    }
    func testOlderMessagesLoadWhenTheFirstLoadedOneIsGone() async throws {
        let model = try await start()
        XCTAssertEqual(model.posts.first?.id, 61)
        remove(61, 62, 63) // The third is stepped over, and still has to go.
        await model.loadOlder()
        XCTAssertNil(model.error); XCTAssertTrue(model.canLoadOlder)
        XCTAssertEqual(model.posts.map(\.id), (31...90).filter { ![61, 62, 63].contains($0) }.map(Int64.init))
    }
    func testARefreshShowsTheNewestWhenNothingLoadedIsLeft() async throws {
        let model = try await start()
        model.noteTimelineViewport(postID: 70, atBottom: false, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        for id in 61...90 { remove(id) }
        await refresh(model)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id), (31...60).map(Int64.init))
    }
    func testAMessageDeletedDuringARefreshIsNotMistakenForTheReadersPlace() async throws {
        let model = try await start()
        model.noteTimelineViewport(postID: 70, atBottom: false, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        server.posts[23]? += (91...140).map { SessionTestServer.post($0, in: 23) }
        server.gone = [111] // The newest page still shows it, but nothing can be read around it any more.
        await refresh(model)
        XCTAssertFalse(model.deletedPostIDs.contains(70))
        XCTAssertTrue(model.posts.contains { $0.id == 70 })
        server.gone = []; remove(111)
        await refresh(model)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id).suffix(80), (60...140).filter { $0 != 111 }.map(Int64.init)[...])
    }
    func testALinkToADeletedMessageSaysSoAndLeadsBack() async throws {
        let model = try await start()
        remove(12)
        XCTAssertTrue(model.navigateToMessage(channelID: 23, postID: 12))
        await model.historyTask?.value
        XCTAssertTrue(model.messageContextUnavailable)
        XCTAssertNil(model.error)
    }
    func testLaterMessagesLoadWhenTheLastLoadedOneIsGone() async throws {
        let model = try await start()
        XCTAssertTrue(model.navigateToMessage(channelID: 23, postID: 20))
        await model.historyTask?.value
        XCTAssertEqual(model.posts.last?.id, 35)
        remove(35)
        await model.loadNewer()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id).filter { $0 > 30 }, (31...65).filter { $0 != 35 }.map(Int64.init))
    }

    private func thread(at reply: Int64? = nil, without missing: Int? = nil) async throws -> NativeChatPreviewModel {
        server.posts[23] = [SessionTestServer.post(1, in: 23, replies: 80)] + (2...81).map { SessionTestServer.post($0, in: 23, thread: 1) }
        if let missing { remove(missing) }
        let model = try await start()
        await model.openThread(try XCTUnwrap(model.posts.first), around: reply)
        return model
    }
    func testRepliesLoadAndRefreshAroundOnesThatAreGone() async throws {
        let model = try await thread()
        XCTAssertEqual(model.replies.first?.id, 52)
        remove(52, 60)
        await model.loadOlderReplies()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.replies.map(\.id), (22...81).filter { $0 != 52 }.map(Int64.init))
        model.noteThreadViewport(postID: 60, atBottom: false, token: model.nativeThreadViewportToken, account: model.accountGeneration, channelID: 23, rootID: 1)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.replies.map(\.id), (22...81).filter { ![52, 60].contains($0) }.map(Int64.init))
    }
    func testAThreadOpenedAtAReplyRefreshesWhenItsLastLoadedReplyIsGone() async throws {
        let model = try await thread(at: 20)
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.last?.id, 50)
        model.noteThreadViewport(postID: 25, atBottom: false, token: model.nativeThreadViewportToken, account: model.accountGeneration, channelID: 23, rootID: 1)
        remove(50)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertNil(model.error)
        await model.loadNewerReplies()
        XCTAssertNil(model.error)
        XCTAssertFalse(model.replies.contains { $0.id == 50 }); XCTAssertTrue(model.replies.contains { $0.id == 51 })
    }
    func testALinkToADeletedReplyShowsTheOthersWithItsNotice() async throws {
        let model = try await thread(at: 70, without: 70)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.threadRoot?.id, 1); XCTAssertEqual(model.replies.last?.id, 81)
        XCTAssertEqual(model.threadContextIssue, .unavailable)
    }

    func testDeletingAMessageThatIsAlreadyGoneRemovesIt() async throws {
        let model = try await start(), post = try XCTUnwrap(model.posts.first { $0.id == 90 })
        try await server.wait("settings") { model.canEditOrDeleteMessage(post) }
        remove(90)
        await model.delete(try XCTUnwrap(model.reviewMessageDeletion(post, inThread: false)), includingReplies: false)
        XCTAssertFalse(model.posts.contains { $0.id == 90 })
        XCTAssertNil(model.error)
    }
    func testAnEditOfADeletedMessageKeepsItsText() async throws {
        let model = try await start(), post = try XCTUnwrap(model.posts.first { $0.id == 90 }), owner = UUID()
        try await server.wait("settings") { model.canEditOrDeleteMessage(post) }
        model.beginMessageEditing(owner: owner, post: post) { "New words" }
        remove(90)
        let saved = await model.edit(post, text: "New words", owner: owner, session: model.messageEditorSession(owner: owner))
        XCTAssertFalse(saved)
        XCTAssertTrue(model.editedMessageWasDeleted(owner: owner))
        XCTAssertEqual(model.activeMessageEditor, owner)
    }
}
