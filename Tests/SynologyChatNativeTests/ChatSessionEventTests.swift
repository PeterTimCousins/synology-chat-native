import XCTest
@testable import SynologyChatNative

@MainActor final class ChatSessionEventTests: XCTestCase {
    private let server = SessionTestServer()

    private func live(draftStore: NativeDraftStore? = nil, encryption: ChatEncryptionSession? = nil) async throws -> NativeChatPreviewModel {
        let model = server.model(draftStore: draftStore, encryption: encryption)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        try await server.wait("resync") { model.directoryIsCurrent }
        return model
    }
    private func open(_ id: Int64, in model: NativeChatPreviewModel) async {
        model.selection = id; model.loadSelection(); await model.historyTask?.value
    }
    private func push(_ packet: String) { server.sockets.last?.push("42" + packet) }

    // MARK: Hidden for everyone

    func testAChannelHiddenForEveryoneClosesAfterAnUnsavedEdit() async throws {
        server.channels.append(SessionTestServer.channel(1))
        let model = try await live()
        await open(1, in: model)
        model.draft = "Unsent words"
        let owner = UUID(); model.beginMessageEditing(owner: owner)
        server.channels[3] = SessionTestServer.channel(1, more: ["hide_global_at": 500])
        push(#"["client.channel.update",{"channel_id":1}]"#)
        try await server.wait("update") { model.selectedChannel?.isGloballyHidden == true }
        XCTAssertEqual(model.selection, 1, "An unsaved edit must not disappear")
        model.endMessageEditing(owner: owner)
        try await server.wait("left") { model.selection == 5 }
        XCTAssertEqual(model.visibleNotices.map(\.text), ["The administrator has hidden Channel 1."])
        XCTAssertEqual(model.drafts[1], "Unsent words")
    }

    // MARK: Bulk deletion

    func testBulkDeletionReplacesTheOpenConversationAndThread() async throws {
        server.posts[23] = [SessionTestServer.post(100, in: 23, replies: 2), SessionTestServer.post(101, in: 23),
                            SessionTestServer.post(110, in: 23, thread: 100), SessionTestServer.post(111, in: 23, thread: 100)]
        let model = try await live()
        await open(23, in: model)
        await model.openThread(try XCTUnwrap(model.posts.first))
        XCTAssertEqual(model.replies.map(\.id), [110, 111])
        model.draft = "Unsent words"; model.replyDraft = "Unsent reply"
        server.posts[23] = [SessionTestServer.post(100, in: 23, replies: 1), SessionTestServer.post(111, in: 23, thread: 100)]
        push(#"["client.post.delete_batch",{"channel_id_list":[23]}]"#)
        try await server.wait("rows removed") { model.posts.map(\.id) == [100] && model.replies.map(\.id) == [111] }
        XCTAssertEqual(model.threadRoot?.id, 100)
        XCTAssertEqual(model.draft, "Unsent words"); XCTAssertEqual(model.replyDraft, "Unsent reply")
    }

    func testBulkDeletionElsewhereOrDuringAnEditDoesNotReplaceTheRows() async throws {
        server.posts[23] = [SessionTestServer.post(100, in: 23), SessionTestServer.post(101, in: 23)]
        let model = try await live()
        await open(23, in: model)
        server.posts[23] = [SessionTestServer.post(100, in: 23)]
        push(#"["client.post.delete_batch",{"channel_id_list":[24]}]"#)
        push(#"["client.post.delete_batch",{"channel_id_list":"all"}]"#)
        try await server.settle()
        XCTAssertEqual(model.posts.map(\.id), [100, 101])
        let owner = UUID(); model.beginMessageEditing(owner: owner)
        push(#"["client.post.delete_search_list",{"channel_id_list":[23]}]"#)
        try await server.settle()
        XCTAssertEqual(model.posts.map(\.id), [100, 101])
        model.endMessageEditing(owner: owner)
        try await server.wait("deferred reload") { model.posts.map(\.id) == [100] }
    }

    func testBulkDeletionKeepsAMessageThatIsStillBeingOpened() async throws {
        server.posts[23] = (100...104).map { SessionTestServer.post($0, in: 23) }
        let model = try await live()
        await open(23, in: model)
        let deletion = ChatLiveEvent(name: "client.post.delete_batch", payload: .object(["channel_id_list": .array([.integer(23)])]))
        XCTAssertTrue(model.navigateToMessage(channelID: 23, postID: 102))
        model.handleLiveEvent(deletion)
        await model.historyTask?.value
        XCTAssertTrue(model.viewingMessageContext)
        XCTAssertEqual(model.scrollPostID, 102)
        model.handleLiveEvent(deletion)
        await model.historyTask?.value
        XCTAssertFalse(model.viewingMessageContext, "A message already shown gives way to the newest history")
    }

    func testBulkDeletionKeepsAThreadReplyThatIsStillBeingOpened() async throws {
        server.posts[23] = [SessionTestServer.post(100, in: 23, replies: 2), SessionTestServer.post(110, in: 23, thread: 100),
                            SessionTestServer.post(111, in: 23, thread: 100)]
        let model = try await live()
        await open(23, in: model)
        XCTAssertTrue(model.navigateToMessage(channelID: 23, postID: 110, threadID: 100))
        for _ in 0..<100_000 where !(model.loadingThread && model.threadRoot != nil) { await Task.yield() }
        XCTAssertTrue(model.loadingThread)
        model.handleLiveEvent(.init(name: "client.post.delete_batch", payload: .object(["channel_id_list": .array([.integer(23)])])))
        await model.historyTask?.value
        XCTAssertEqual(model.threadRoot?.id, 100)
        XCTAssertEqual(model.nativeThreadScrollPostID, 110)
    }

    // MARK: Sign-in warnings

    func testASignInWarningStaysAfterTheConversationLoads() async throws {
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await model.signIn(using: SessionTestServer.account(), warning: "This Mac could not be trusted.")
        try await server.wait("live") { model.liveStatus == .live }
        try await server.wait("resync") { model.directoryIsCurrent }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        XCTAssertEqual(model.visibleNotices.map(\.text), ["This Mac could not be trusted."])
    }

    // MARK: Bot notices

    func testABotFailureIsExplainedOnlyWhereItHappened() async throws {
        server.users.append(["user_id": 6, "username": "build", "nickname": "Build bot", "type": "chatbot", "has_url": true])
        let model = try await live()
        await open(23, in: model)
        push(#"["client.bot.msg",{"type":"outgoing_fail","channel_id":24,"bot_id":6}]"#)
        push(#"["client.bot.msg",{"type":"something_new","channel_id":23,"bot_id":6}]"#)
        try await server.settle()
        XCTAssertTrue(model.sessionNotices.isEmpty)
        push(#"["client.bot.msg",{"type":"outgoing_fail","channel_id":0,"bot_id":6}]"#)
        try await server.wait("notice") { !model.visibleNotices.isEmpty }
        XCTAssertEqual(model.visibleNotices.map(\.text),
                       ["Build bot did not receive the message because its server did not respond. Contact the bot’s owner."])
        push(#"["client.bot.msg",{"type":"outgoing_fail","channel_id":23,"bot_id":6}]"#)
        try await server.settle()
        XCTAssertEqual(model.visibleNotices.count, 1, "Repeated failures do not pile up")
        XCTAssertTrue(model.posts.isEmpty, "The notice is not a message")
        model.selection = 24
        XCTAssertTrue(model.visibleNotices.isEmpty)
    }

    // MARK: Losing access

    func testRemovingThisAccountSignsOutAndKeepsItsDrafts() async throws {
        let store = NativeDraftStore()
        let model = try await live(draftStore: store)
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        await open(23, in: model)
        model.draft = "Unsent words"
        push(#"["client.user.delete",11]"#)
        try await server.settle()
        XCTAssertTrue(model.connected, "Another person was removed")
        push(#"["client.user.delete",10]"#)
        try await server.wait("signed out") { !model.connected }
        XCTAssertEqual(model.visibleNotices.map(\.text), ["You no longer have access to Synology Chat. Contact your administrator."])
        XCTAssertTrue(model.channels.isEmpty && model.posts.isEmpty && model.directory.isEmpty)
        XCTAssertEqual(try store.activate(scope: scope).map(\.text), ["Unsent words"])
    }

    func testTurningGuestAccessOffSignsOutOnlyGuests() async throws {
        for (kind, stays) in [("dsm", true), ("guest", false)] {
            server.users = [SessionTestServer.me.merging(["human_type": kind]) { $1 }]
            let model = try await live()
            push(#"["client.setting.update",{"allow_guest":true}]"#)
            try await server.wait("policy") { model.serverPolicy.allowGuest == true }
            XCTAssertTrue(model.connected)
            push(#"["client.setting.update",{"allow_guest":false}]"#)
            try await server.settle()
            XCTAssertEqual(model.connected, stays, kind)
            XCTAssertEqual(model.visibleNotices.count, stays ? 0 : 1)
            model.signOutLocally()
        }
    }

    // MARK: Encryption keys changed elsewhere

    private struct Keys: Decodable { let password, publicKey, wrappedPrivateKey: String }
    func testAKeyChangeElsewhereIsExplainedOnlyWhenItLocksThisWindow() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let keys = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: url))
        func account(_ pub: String, _ priv: String) -> [String: Any] {
            SessionTestServer.me.merging(["user_props": ["key_pair": ["public_key": pub, "private_key_enc": priv]]]) { $1 }
        }
        let newKey = Data(repeating: 7, count: 32).base64EncodedString()
        for (changed, unlocked, text) in [
            (account(keys.publicKey, "AAAA"), true, "Your encryption password was changed on another device. Unlock again with the new password."),
            (account(newKey, "AAAA"), true, "Your encryption keys were replaced on another device. Unlock again to read encrypted conversations."),
            (account(newKey, "AAAA"), false, nil)
        ] as [([String: Any], Bool, String?)] {
            server.users = [account(keys.publicKey, keys.wrappedPrivateKey)]
            let model = try await live()
            if unlocked { try model.unlockEncryption(password: keys.password) }
            server.users = [changed]
            push(#"["client.user.updatekey",{"user_id":10}]"#)
            try await server.settle()
            XCTAssertFalse(model.encryptionUnlocked)
            XCTAssertEqual(model.visibleNotices.map(\.text), text.map { [$0] } ?? [])
            model.signOutLocally()
            XCTAssertTrue(model.sessionNotices.isEmpty)
        }
    }

    // MARK: Permissions

    func testPermissionsAreReadAgainAfterReconnecting() async throws {
        server.acls = ["guest_manage"]
        let model = try await live()
        XCTAssertEqual(model.channelPermissions?.acls.map(\.acl_name), ["guest_manage"])
        server.acls = nil
        let reads = server.calls.filter { $0 == "SYNO.Chat.Misc.acl" }.count
        await model.reconnect()
        try await server.wait("failed read") { server.calls.filter { $0 == "SYNO.Chat.Misc.acl" }.count > reads }
        try await server.settle()
        XCTAssertEqual(model.channelPermissions?.acls.map(\.acl_name), ["guest_manage"], "A failed read keeps the last permissions")
        server.acls = ["archive_manage"]
        await model.reconnect()
        try await server.wait("new permissions") { model.channelPermissions?.acls.map(\.acl_name) == ["archive_manage"] }
    }

    // MARK: Refused live connections

    func testTheReasonIsReadFromBothPacketShapes() throws {
        XCTAssertEqual(try ChatSocketFrame.parse(#"44{"code":505}"#), .rejected(code: 505))
        XCTAssertEqual(try ChatSocketFrame.parse(#"44"{\"code\":504}""#), .rejected(code: 504))
        XCTAssertEqual(try ChatSocketFrame.parse(#"44"Unauthorized""#), .rejected(code: nil))
        XCTAssertEqual(try ChatSocketFrame.parse("44"), .rejected(code: nil))
    }

    func testAServerUpdateReconnectsOnceWithTheNewVersion() async throws {
        let model = try await live()
        await open(23, in: model)
        model.draft = "Unsent words"
        server.version = "2.0"
        server.greeting = nil
        server.sockets.last?.push(#"44{"code":505}"#)
        try await server.wait("resumed") { server.versionsOffered == ["1.0", "2.0"] && model.liveStatus == .live }
        XCTAssertTrue(model.visibleNotices.isEmpty, "The explanation goes when the connection works again")
        XCTAssertEqual(model.selection, 23); XCTAssertEqual(model.draft, "Unsent words")
    }

    func testARepeatedRefusalStopsAndAManualReconnectReadsTheVersionAgain() async throws {
        server.greeting = [#"44{"code":505}"#]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("refused") { model.liveStatus == .rejected }
        try await server.settle()
        XCTAssertEqual(server.versionsOffered, ["1.0"], "The same version is not offered again by itself")
        XCTAssertEqual(model.visibleNotices.map(\.text), [ChatAPIError.server(505).message()])
        server.version = "2.0"; server.greeting = nil
        await model.reconnect()
        try await server.wait("live") { model.liveStatus == .live }
        XCTAssertEqual(server.versionsOffered, ["1.0", "2.0"])
        XCTAssertTrue(model.visibleNotices.isEmpty)
    }

    func testOtherRefusalsAreExplained() async throws {
        server.greeting = [#"44{"code":119}"#]
        let expired = server.model()
        await server.connect(expired)
        try await server.wait("expired") { !expired.visibleNotices.isEmpty }
        XCTAssertTrue(expired.connected)
        XCTAssertEqual(server.versionsOffered.count, 1)
        expired.signOutLocally()
        server.greeting = [#"44{"code":504}"#]
        let guest = server.model()
        await server.connect(guest)
        try await server.wait("guest signed out") { !guest.connected && !guest.visibleNotices.isEmpty }
        XCTAssertTrue(guest.channels.isEmpty)
    }

    // MARK: Identifying the account

    func testChatLoginIsUsedOnlyWhenTheNameIsUnknown() async throws {
        _ = try await live()
        XCTAssertFalse(server.calls.contains("SYNO.Chat.User.login"))
        server.login = ["success": true, "data": ["user": ["user_id": 10]]]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model, username: "person@example.invalid")
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.User.login" }.count, 1)
        XCTAssertEqual(model.userID, 10)
        XCTAssertTrue(model.visibleNotices.isEmpty)
    }

    func testARefusedChatLoginIsExplained() async throws {
        server.login = ["success": false, "error": ["code": 504]]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model, username: "unknown")
        XCTAssertNil(model.userID)
        XCTAssertEqual(model.visibleNotices.map(\.text), [ChatAPIError.server(504).message()])
        model.signOutLocally()
        server.login = ["success": false, "error": ["code": 102]]
        await server.connect(model, username: "unknown")
        XCTAssertTrue(model.visibleNotices.isEmpty, "An older server without this call signs in as before")
    }
}
