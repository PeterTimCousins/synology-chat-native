import XCTest
@testable import SynologyChatNative

@MainActor final class NativeLastConversationTests: XCTestCase {
    private let server = SessionTestServer()
    private let last = NativeLastConversations(defaults: MemoryDefaults())

    /// Even a removed preference suite leaves a file behind, so nothing here reaches the disk.
    private final class MemoryDefaults: UserDefaults {
        private var values: [String: Any] = [:]
        override func dictionary(forKey name: String) -> [String: Any]? { values[name] as? [String: Any] }
        override func set(_ value: Any?, forKey name: String) { values[name] = value }
    }

    /// A new model stands for the next launch of the app.
    private func launch(as username: String = "synthetic", encryption: ChatEncryptionSession? = nil,
                        before: (NativeChatPreviewModel) -> Void = { _ in }) async -> NativeChatPreviewModel {
        let model = server.model(encryption: encryption, lastConversations: last)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        before(model)
        await server.connect(model, username: username)
        await model.historyTask?.value
        return model
    }

    private func accountScope() async throws -> String {
        let model = await launch()
        defer { model.signOutLocally() }
        return try XCTUnwrap(model.notificationRouting.activeScope)
    }

    func testTheLastConversationOpensAgainAndOnlyItsNumberIsStored() async throws {
        let first = await launch()
        XCTAssertEqual(first.selection, 5, "A first sign-in opens the private space")
        first.selection = 24; first.loadSelection()
        let scope = try XCTUnwrap(first.notificationRouting.activeScope)
        XCTAssertEqual(last.channelID(scope: scope), 24)
        let stored = try XCTUnwrap(last.defaults.dictionary(forKey: "nativeLastConversations"))
        XCTAssertEqual(stored.keys.map { $0 }, [scope])
        XCTAssertEqual(stored[scope] as? Int, 24)
        first.signOutLocally()
        XCTAssertEqual(last.channelID(scope: scope), 24, "Signing out keeps the place")

        server.posts[24] = [SessionTestServer.post(100, in: 24)]
        let second = await launch()
        XCTAssertEqual(second.selection, 24)
        // Going live can replace the first history read before it finishes.
        try await server.wait("history") { second.posts.map(\.id) == [100] }
    }

    func testAnotherAccountDoesNotInheritIt() async throws {
        server.users.append(["user_id": 11, "username": "other", "nickname": "Other", "type": "human", "human_type": "dsm"])
        let first = await launch()
        first.selection = 24
        first.signOutLocally()
        let other = await launch(as: "other")
        XCTAssertEqual(other.selection, 5)
    }

    func testAMissingLeftOrHiddenConversationFallsBackToThePrivateSpace() async throws {
        let scope = try await accountScope()
        for replacement: [String: Any]? in [nil, SessionTestServer.channel(24, more: ["is_joined": false]),
                                            SessionTestServer.channel(24, more: ["last_hide_at": 900, "last_post_at": 100])] {
            last.remember(24, scope: scope)
            server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]), SessionTestServer.channel(23)]
                + (replacement.map { [$0] } ?? [])
            let model = await launch()
            XCTAssertEqual(model.selection, 5, "\(String(describing: replacement))")
            model.signOutLocally()
        }
    }

    func testAWaitingNotificationWins() async throws {
        let scope = try await accountScope()
        last.remember(24, scope: scope)
        server.posts[23] = [SessionTestServer.post(100, in: 23)]
        let click = try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": "23", "nativePostID": "100"]))
        let model = await launch { $0.receiveNotification(click) }
        XCTAssertNotEqual(model.selection, 24)
        try await server.wait("notification") { model.selection == 23 }
    }

    func testANotificationForAMissingConversationStillOpensTheLastOne() async throws {
        let scope = try await accountScope()
        last.remember(24, scope: scope)
        let click = try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": "99", "nativePostID": "100"]))
        let model = await launch { $0.receiveNotification(click) }
        try await server.wait("fallback") { model.selection == 24 }
        model.loadSelection() // The window does this when the selection changes.
        try await server.settle()
        XCTAssertEqual(model.visibleNotices.map(\.text), ["This notification's conversation is no longer available."])
        XCTAssertNil(model.notificationRouting.pending)
    }

    func testAChannelHiddenUnderTheServerDefaultIsNotReturnedTo() async throws {
        let model = await launch()
        model.selection = 24; model.selection = 23; model.loadSelection()
        try await server.wait("live") { model.liveStatus == .live }
        server.sockets.last?.push(#"42["client.setting.update",{"notify_type":"mention"}]"#)
        server.channels = [server.channels[0], SessionTestServer.channel(24, more: ["last_hide_at": 900, "last_view_at": 100, "unread": 1,
            "preferences": ["notification_desktop": "by_admin_console"]])]
        server.sockets.last?.push(#"42["client.channel.update",{"channel_id":24}]"#)
        try await server.wait("fallback") { model.selection != 23 }
        XCTAssertEqual(model.serverPolicy.notifyType, "mention")
        model.selection = 24; model.selection = 5
        server.sockets.last?.push(#"42["client.channel.close",{"channel_id":5}]"#)
        try await server.wait("closed") { model.selection != 5 }
        XCTAssertNil(model.selection, "Opening a hidden channel would mark it as read and show it again")
    }

    func testALockedEncryptedConversationOpensWithoutReadingIt() async throws {
        let scope = try await accountScope()
        last.remember(24, scope: scope)
        server.channels[2] = SessionTestServer.channel(24, more: ["encrypted": true])
        try await server.settle() // The first model may still have a read on its way.
        server.calls = []
        let model = await launch()
        XCTAssertEqual(model.selection, 24)
        XCTAssertFalse(model.canRead(24))
        XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.list"))
    }

    func testMalformedStoredValuesAreIgnored() {
        let scope = String(repeating: "a", count: 64)
        last.defaults.set([scope: "24"], forKey: "nativeLastConversations")
        XCTAssertNil(last.channelID(scope: scope))
        last.defaults.set([scope: -4], forKey: "nativeLastConversations")
        XCTAssertNil(last.channelID(scope: scope))
        last.remember(0, scope: scope); last.remember(7, scope: "short")
        XCTAssertNil(last.channelID(scope: scope)); XCTAssertNil(last.channelID(scope: "short"))
    }

    func testLosingAConversationOpensThePrivateSpaceWithAnExplanation() async throws {
        let model = await launch()
        model.selection = 23; model.selection = 24; model.loadSelection()
        model.draft = "Unsent words"
        try await server.wait("live") { model.liveStatus == .live }
        server.channels.removeLast()
        server.sockets.last?.push(#"42["client.channel.disjoin",{"channel_id":24}]"#)
        try await server.wait("left") { model.selection == 5 }
        XCTAssertEqual(model.visibleNotices.map(\.text), ["This conversation is no longer available."])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.drafts[24], "Unsent words")
        model.dismissNotice(try XCTUnwrap(model.visibleNotices.first?.id))
        XCTAssertTrue(model.visibleNotices.isEmpty)
    }

    func testAConversationClosedByAnotherPersonLeavesForThePrivateSpaceWithoutTheKeyboard() async throws {
        let model = await launch()
        model.selection = 23; model.selection = 24; model.loadSelection()
        try await server.wait("live") { model.liveStatus == .live }
        XCTAssertFalse(model.movedByApp)
        server.channels.removeLast()
        server.sockets.last?.push(#"42["client.channel.close",{"channel_id":24}]"#)
        try await server.wait("closed") { model.selection == 5 }
        XCTAssertTrue(model.movedByApp, "Typing must not go on in a conversation nobody chose")
        XCTAssertEqual(model.visibleNotices.map(\.text), ["This conversation is no longer available."])
        XCTAssertTrue(model.connected)
        model.selection = 23
        XCTAssertFalse(model.movedByApp)
    }
}
