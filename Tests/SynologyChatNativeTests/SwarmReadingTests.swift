import UserNotifications
import XCTest
@testable import SynologyChatNative

/// What is marked read, and what becomes of notifications and of the replies written in them.
@MainActor final class SwarmReadingTests: XCTestCase {
    private var server = SessionTestServer()
    private var views: [[String: String]] = []

    private func other(_ id: Int, in channel: Int, thread: Int = 0, replies: Int = 0) -> [String: Any] {
        SessionTestServer.post(id, in: channel, thread: thread, replies: replies).merging(["creator_id": 11]) { $1 }
    }
    /// The server's own way to answer: rows before and after an anchor, or the newest ones.
    private func page(_ fields: [String: String]) -> [String: Any]? {
        let channel = Int(fields["channel_id"] ?? "") ?? 0, thread = Int(fields["thread_id"] ?? "") ?? 0
        let rows = (server.posts[channel] ?? []).filter { ($0["thread_id"] as? Int ?? 0) == thread }.sorted { ($0["post_id"] as! Int) < ($1["post_id"] as! Int) }
        let before = Int(fields["prev_count"] ?? "") ?? 30, after = Int(fields["next_count"] ?? "") ?? 0
        guard let anchor = fields["post_id"].flatMap(Int.init) else { return ["posts": Array(rows.suffix(before))] }
        func id(_ row: [String: Any]) -> Int { row["post_id"] as! Int }
        return ["posts": Array(rows.filter { id($0) < anchor }.suffix(before)) + rows.filter { id($0) == anchor } + Array(rows.filter { id($0) > anchor }.prefix(after))]
    }
    private func start(notifications: NativeChatNotifications? = nil, draftStore: NativeDraftStore? = nil, open: Bool = true,
                       lastConversations: NativeLastConversations? = nil) async throws -> NativeChatPreviewModel {
        for call in ["SYNO.Chat.Channel.view", "SYNO.Chat.Post.Subscribe.view", "SYNO.Chat.Channel.enter", "SYNO.Chat.Channel.leave"] {
            server.answers[call] = { [weak self] fields in
                if call.hasSuffix(".view") { self?.views.append(fields.merging(["call": call]) { $1 }) }
                return [:]
            }
        }
        server.extraAPIs = ["SYNO.Chat.Post.Subscribe", "SYNO.Chat.User.Preference"]
        server.answers["SYNO.Chat.Post.list"] = { [weak self] in self?.page($0) }
        let model = server.model(draftStore: draftStore, lastConversations: lastConversations)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        if open { model.selection = 23; model.loadSelection(); await model.historyTask?.value }
        return model
    }
    private func destination(_ model: NativeChatPreviewModel, channel: Int = 24, post: Int = 7, thread: Int? = nil, more: [AnyHashable: Any] = [:]) throws -> ChatNotificationDestination {
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        let info: [AnyHashable: Any] = ["nativeAccountScope": scope, "nativeChannelID": String(channel), "nativePostID": String(post),
                                        "nativeThreadID": thread.map(String.init) ?? ""]
        return try XCTUnwrap(ChatNotificationDestination(userInfo: info.merging(more) { $1 }))
    }
    private func live(_ model: NativeChatPreviewModel, _ name: String, _ id: Int, in channel: Int, thread: Int = 0) {
        model.handleLiveEvent(.init(name: name, payload: .object(["channel_id": .integer(Int64(channel)), "post_id": .integer(Int64(id)), "thread_id": .integer(Int64(thread))])))
    }

    // MARK: Mark as Read on one notification

    func testMarkAsReadCoversOnlyTheNotifiedMessageAndNoThread() async throws {
        server.channels = [SessionTestServer.channel(23), SessionTestServer.channel(24, more: ["unread": 2, "unread_thread": ["5": 3]])]
        server.posts[24] = [other(6, in: 24), other(7, in: 24), other(8, in: 24)]
        let model = try await start()
        await model.markNotificationRead(try destination(model))
        XCTAssertEqual(views.map { $0["call"] }, ["SYNO.Chat.Channel.view"], "Followed threads stay unread")
        XCTAssertEqual(views.first?["last_view_at"], "7", "The later message was never seen")
        // An older notification cannot move the reading position back.
        server.channels[1]["last_view_at"] = 9
        try await server.wait("list") { model.channels.first { $0.id == 24 }?.last_view_at == 9 }
        await model.markNotificationRead(try destination(model))
        XCTAssertEqual(views.count, 1)
        XCTAssertNil(model.error)
    }
    func testMarkAsReadIncludesOwnMessagesDirectlyAfterTheNotifiedOne() async throws {
        server.posts[24] = [other(7, in: 24), SessionTestServer.post(8, in: 24), other(9, in: 24), SessionTestServer.post(10, in: 24)]
        let model = try await start()
        await model.markNotificationRead(try destination(model))
        XCTAssertEqual(views.first?["last_view_at"], "8")
    }
    func testAWaitingMarkAsReadSurvivesAMissingLiveConnectionAndLeavesLaterRepliesUnread() async throws {
        server.posts[24] = [other(5, in: 24, replies: 2), other(7, in: 24, thread: 5), other(8, in: 24, thread: 5)]
        let model = try await start(), target = try destination(model, thread: 5)
        model.liveStatus = .offline
        await model.markNotificationRead(target)
        XCTAssertTrue(views.isEmpty)
        model.liveStatus = .live; model.resyncAfterConnection()
        try await server.settle()
        XCTAssertTrue(views.isEmpty, "The server can only mark the whole thread, and reply 8 was not seen")
        await model.markNotificationRead(try destination(model, post: 8, thread: 5))
        XCTAssertEqual(views.map { $0["thread_id"] }, ["5"])
        server.refusals["SYNO.Chat.Post.Subscribe.view"] = 105
        await model.markNotificationRead(try destination(model, post: 8, thread: 5))
        XCTAssertNotNil(model.error, "A failure is not hidden")
    }
    func testLockedConversationsCanBeMarkedReadWithTheirThreads() async throws {
        server.channels = [SessionTestServer.channel(23), SessionTestServer.channel(24, more: ["encrypted": true, "unread_thread": ["5": 3]])]
        let model = try await start()
        XCTAssertFalse(model.canRead(24))
        await model.markRead([24])
        XCTAssertEqual(views.map { $0["call"] }, ["SYNO.Chat.Post.Subscribe.view"])
    }

    // MARK: What was never shown is not read

    func testAConversationThatFailedToLoadIsReadAgainInsteadOfShowingOnlyTheNextMessage() async throws {
        server.posts[24] = (1...5).map { other($0, in: 24) }
        let model = try await start()
        server.refusals["SYNO.Chat.Post.list"] = 400
        model.selection = 24; model.loadSelection(); await model.historyTask?.value
        XCTAssertTrue(model.posts.isEmpty); XCTAssertTrue(model.holdsReadMarks)
        server.refusals = [:]
        server.posts[24]!.append(other(6, in: 24))
        live(model, "client.post.create", 6, in: 24)
        try await server.wait("whole page") { model.posts.map(\.id) == Array(1...6) }
        try await server.wait("done") { !model.loadingHistory }
        XCTAssertFalse(model.refreshFailed)
    }
    func testAMissingArrivalHoldsTheReadMarksUntilTheGapIsFilled() async throws {
        let usual = ChatReadReceiptRetry.arrivalDelays; ChatReadReceiptRetry.arrivalDelays = [0.01, 0.01]; defer { ChatReadReceiptRetry.arrivalDelays = usual }
        server.posts[23] = [other(1, in: 23), other(2, in: 23)]
        let model = try await start()
        server.unreachable = true
        live(model, "client.post.create", 3, in: 23)
        try await server.wait("reported") { model.refreshFailed }
        server.unreachable = false
        server.posts[23]! += [other(3, in: 23), other(4, in: 23)]
        live(model, "client.post.create", 4, in: 23)
        try await server.wait("next") { model.posts.last?.id == 4 }
        XCTAssertTrue(model.holdsReadMarks)
        model.updateReadingVisibility(active: true, atBottom: true)
        model.loadSelection(preservingThread: true, preservingViewport: true); await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), [1, 2, 3, 4]); XCTAssertFalse(model.holdsReadMarks)
    }
    func testAThreadThatFailedToOpenIsNeitherReadNorShownWithOneReply() async throws {
        server.posts[23] = [other(1, in: 23, replies: 3)] + (2...4).map { other($0, in: 23, thread: 1) }
        let model = try await start(), root = try XCTUnwrap(model.posts.first)
        server.refusals["SYNO.Chat.Post.list"] = 400
        await model.openThread(root)
        XCTAssertTrue(model.threadIncomplete); XCTAssertNotNil(model.error); XCTAssertFalse(model.showsEmptyThread)
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        XCTAssertNil(model.visibleLocation(inThread: true))
        try await server.settle()
        XCTAssertTrue(views.isEmpty)
        server.refusals = [:]
        server.posts[23]!.append(other(5, in: 23, thread: 1))
        live(model, "client.post.create", 5, in: 23, thread: 1)
        try await server.wait("all replies") { model.replies.map(\.id) == [2, 3, 4, 5] && !model.loadingThread }
        XCTAssertFalse(model.threadIncomplete); XCTAssertNil(model.error)
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        try await server.wait("read") { self.views.count == 1 }
    }
    func testClosingAThreadThatFailedToOpenTakesItsErrorAway() async throws {
        server.posts[23] = [other(1, in: 23, replies: 1), other(2, in: 23, thread: 1)]
        let model = try await start(), root = try XCTUnwrap(model.posts.first)
        server.refusals["SYNO.Chat.Post.list"] = 400
        await model.openThread(root); XCTAssertNotNil(model.error)
        model.closeThread(); XCTAssertNil(model.error); XCTAssertFalse(model.threadIncomplete)
    }
    func testAnOpenThreadIsNotReadAfterAReconnectUntilMissedRepliesAreLoaded() async throws {
        server.posts[23] = [other(1, in: 23, replies: 3)] + (2...4).map { other($0, in: 23, thread: 1) }
        let model = try await start()
        await model.openThread(try XCTUnwrap(model.posts.first))
        XCTAssertEqual(model.replies.map(\.id), [2, 3, 4]); XCTAssertFalse(model.threadIncomplete)
        // More than one page is missed, and the refresh fails.
        server.posts[23]! += (5...50).map { other($0, in: 23, thread: 1) }
        server.refusals["SYNO.Chat.Post.list"] = 400
        model.resyncAfterConnection(); await model.historyTask?.value
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        try await server.settle()
        XCTAssertTrue(views.isEmpty); XCTAssertTrue(model.threadIncomplete)
        // The next live reply does not hide the gap.
        server.refusals = [:]
        server.posts[23]!.append(other(51, in: 23, thread: 1))
        live(model, "client.post.create", 51, in: 23, thread: 1)
        try await server.wait("arrival") { model.replies.last?.id == 51 }
        XCTAssertTrue(model.threadIncomplete)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id), Array(2...51)); XCTAssertFalse(model.threadIncomplete)
    }

    func testAThreadReadToItsLastReplyIsMarkedReadAndShowsTheNextOne() async throws {
        server.posts[23] = [other(1, in: 23, replies: 50)] + (2...50).map { other($0, in: 23, thread: 1) }
        let model = try await start()
        await model.openThread(try XCTUnwrap(model.posts.first), around: 10)
        XCTAssertTrue(model.threadViewingContext); XCTAssertTrue(model.canLoadNewerReplies)
        let reader = model.nativeThreadViewportToken
        for _ in 0..<3 where model.canLoadNewerReplies { await model.loadNewerReplies() }
        XCTAssertEqual(model.replies.last?.id, 50); XCTAssertFalse(model.threadViewingContext)
        XCTAssertEqual(model.nativeThreadViewportToken, reader)
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        try await server.wait("read") { self.views.count == 1 }
        server.posts[23]!.append(other(51, in: 23, thread: 1))
        live(model, "client.post.create", 51, in: 23, thread: 1)
        try await server.wait("shown") { model.replies.last?.id == 51 }
    }

    // MARK: Withdrawn and unavailable messages

    func testTheFirstMessageOfANewConversationIsNamedAndADeletedOneIsWithdrawn() async throws {
        var requests: [UNNotificationRequest] = [], removed: [String] = []
        let notifications = NativeChatNotifications(submit: { requests.append($0) }, remove: { removed += $0 }, authorize: { true }, delivered: {
            requests.map { .init(identifier: $0.identifier, userInfo: $0.content.userInfo, date: Date(timeIntervalSinceNow: -10)) }
        })
        server.extraAPIs = ["SYNO.Chat.User.Preference"]
        server.answers["SYNO.Chat.User.Preference.get"] = { _ in ["preferences": ["notification_showmessage": true, "notification_browser_active": true, "notification_mute": false]] }
        SessionTestProtocol.server = server
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SessionTestProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in SessionTestSocket(greeting: self.server.greeting) })
        }, notifications: notifications, notificationDefaults: nil)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model); await model.toggleNotifications()
        XCTAssertTrue(model.notificationsEnabled)
        func receive(_ id: Int, in channel: Int) throws {
            let post: [String: Any] = ["post_id": id, "channel_id": channel, "creator_id": 11, "type": "normal", "message": "Hello", "create_at": 4000]
            let payload = try JSONDecoder().decode(ChatJSON.self, from: JSONSerialization.data(withJSONObject: ["post": post]))
            model.handleLiveEvent(.init(name: "client.notification.create", payload: payload))
        }
        // The server has a conversation that this list does not contain yet.
        server.channels.append(SessionTestServer.channel(40, more: ["name": "New team", "unread": 1]))
        XCTAssertFalse(model.channels.contains { $0.id == 40 })
        try receive(1, in: 40)
        try await server.wait("named") { requests.count == 1 }
        XCTAssertEqual(requests[0].content.title, "New team"); XCTAssertTrue(requests[0].content.body.contains("Hello"))
        XCTAssertEqual(requests[0].content.userInfo["nativeEncrypted"] as? String, "0")
        // Nothing is known about this one, so its text stays private.
        try receive(2, in: 41)
        try await server.wait("neutral") { requests.count == 2 }
        XCTAssertFalse(requests[1].content.body.contains("Hello"))
        XCTAssertEqual(requests[1].content.userInfo["nativeEncrypted"] as? String, "1")
        live(model, "client.post.delete", 1, in: 40)
        try await server.wait("withdrawn") { removed.contains(requests[0].identifier) }
    }

    private func delivered(_ id: Int, channel: Int, thread: Int? = nil, scope: String) -> ChatDeliveredNotification {
        .init(identifier: "native-api:\(id)", userInfo: ["nativeAccountScope": scope, "nativeChannelID": String(channel), "nativePostID": String(id),
            "nativeThreadID": thread.map(String.init) ?? "", "nativePostTime": "1000"], date: Date(timeIntervalSinceNow: -60))
    }
    func testADeletedMessageLeavesNotificationCenterAndIsNotAnnouncedLater() async throws {
        let scope = String(repeating: "a", count: 64)
        var removed: [String] = [], submitted: [UNNotificationRequest] = []
        let items = [delivered(1, channel: 5, scope: scope), delivered(2, channel: 5, scope: scope), delivered(3, channel: 5, thread: 1, scope: scope),
                     delivered(1, channel: 5, scope: String(repeating: "b", count: 64))]
        let notifications = NativeChatNotifications(submit: { submitted.append($0) }, remove: { removed += $0 }, authorize: { true }, delivered: { items })
        notifications.activateAccount(scope: scope); await notifications.enable()
        notifications.withdraw(postID: 1, channelID: 5)
        try await server.wait("removed") { removed == ["native-api:1", "native-api:3"] }
        notifications.deliver(.init(channelID: 5, postID: 1, threadID: nil, title: "Plans", body: "Secret", sound: false))
        notifications.deliver(.init(channelID: 5, postID: 9, threadID: nil, title: "Plans", body: "Hi", sound: false))
        try await server.wait("submitted") { !submitted.isEmpty }
        XCTAssertEqual(submitted.map(\.content.body), ["Hi"])
        XCTAssertEqual(submitted.first?.content.threadIdentifier, scope + ":5")
    }
    func testNotificationsOfAConversationThatIsGoneAreRemoved() throws {
        func channel(_ id: Int) throws -> ChatChannel { try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: SessionTestServer.channel(id, more: ["unread": 1]))) }
        let scope = String(repeating: "a", count: 64), gone = delivered(1, channel: 24, scope: scope), kept = delivered(2, channel: 23, scope: scope)
        var review = ChatNotificationReadReview()
        _ = review.update([try channel(23), try channel(24)], requestedAt: Date())
        let update = review.update([try channel(23)], requestedAt: Date())
        XCTAssertTrue(update.covers(gone, scope: scope)); XCTAssertFalse(update.covers(kept, scope: scope))
        XCTAssertTrue(review.update([try channel(23)], requestedAt: Date()).isEmpty)
    }
    func testNotificationTextIsWhatTheConversationShows() {
        XCTAssertEqual(ChatNotificationText.readable("*Ready* @u:12 :smile:", names: [12: "ben"]).replacingOccurrences(of: "\u{FE0F}", with: ""), "Ready @ben 😄")
        XCTAssertEqual(ChatNotificationText.readable("See <https://synthetic.invalid/a|the plan>", names: [:]), "See the plan")
    }

    func testAMessageDeletedBeforeItCouldBeReadDoesNotHoldTheReadMarks() async throws {
        server.posts[23] = [other(1, in: 23)]
        let model = try await start()
        server.answers["SYNO.Chat.Post.get"] = { _ in nil }
        server.refusals["SYNO.Chat.Post.get"] = 400
        live(model, "client.post.create", 2, in: 23)
        try await server.wait("held") { model.holdsReadMarks }
        live(model, "client.post.delete", 2, in: 23)
        try await server.wait("released") { !model.holdsReadMarks && !model.loadingHistory }
        XCTAssertEqual(model.posts.map(\.id), [1])
    }
    func testBadgesLeaveOutConversationsThatTheSidebarNeverShows() throws {
        func channel(_ id: Int, _ more: [String: Any]) throws -> ChatChannel {
            try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: SessionTestServer.channel(id, more: more.merging(["unread": 2]) { $1 })))
        }
        let shown = try channel(23, ["type": "anonymous"])
        XCTAssertGreaterThan(shown.badgeUnreadCount, 0)
        let all = [shown, try channel(24, ["type": "anonymous", "hide_global_at": 5]), try channel(25, ["type": "chatbot", "creator_id": 77])]
        XCTAssertEqual(ChatSidebarProjection.badgeCount(all, blockedBots: [77]), shown.badgeUnreadCount)
    }

    // MARK: Opening from a notification

    func testAClickDuringALookupStillRefreshesTheOpenConversation() async throws {
        server.posts[23] = [other(1, in: 23)]
        let model = try await start()
        model.liveStatus = .reconnecting
        model.receiveNotification(try destination(model, channel: 99))
        XCTAssertTrue(model.notificationAwaitsConnection)
        server.posts[23]!.append(other(2, in: 23))
        model.liveStatus = .live; model.resyncAfterConnection()
        try await server.wait("caught up") { model.posts.map(\.id) == [1, 2] }
        XCTAssertEqual(model.selection, 23)
    }
    func testAWaitingClickDoesNotSwitchWhileThePersonWrites() async throws {
        server.posts[24] = [other(7, in: 24)]
        let model = try await start()
        model.draft = "Before"
        model.liveStatus = .reconnecting
        model.receiveNotification(try destination(model))
        model.draft = "Before and after"
        model.liveStatus = .live; model.resyncAfterConnection()
        XCTAssertEqual(model.selection, 23); XCTAssertTrue(model.notificationAwaitsReader)
        try await server.settle()
        XCTAssertEqual(model.selection, 23, "The refreshed list does not open it either")
        let route = model.notificationRoute
        model.openHeldNotification()
        XCTAssertEqual(model.selection, 24); XCTAssertNotEqual(model.notificationRoute, route); XCTAssertFalse(model.notificationAwaitsReader)
    }

    // MARK: Replies written in a notification

    func testEachReplyIsReportedInItsOwnConversation() async throws {
        server.posts[24] = [other(7, in: 24)]
        let model = try await start()
        server.answers["SYNO.Chat.Post.create"] = { fields in
            fields["channel_id"] == "24" ? SessionTestServer.post(30, in: 24) : nil
        }
        model.liveStatus = .reconnecting
        model.replyFromNotification(try destination(model), text: "First")
        model.replyFromNotification(try destination(model, channel: 5), text: "Second")
        model.liveStatus = .live; model.updateWindowVisibility(true, applicationActive: true); model.resyncAfterConnection()
        try await server.wait("settled") { model.drafts[5] == "Second" && self.views.contains { $0["channel_id"] == "24" } }
        XCTAssertNil(model.drafts[24])
        XCTAssertEqual(model.sessionNotices.compactMap { $0.reply?.channelID }, [5])
        XCTAssertEqual(model.selection, 23, "Somebody working in this window keeps their place")
        model.selection = 5; model.loadSelection(); await model.historyTask?.value
        XCTAssertEqual(model.visibleNotices.compactMap(\.reply).count, 1, "The reason stays above the draft")
        XCTAssertFalse(views.contains { $0["channel_id"] == "5" })
        // Sending it after all settles the notice.
        server.answers["SYNO.Chat.Post.create"] = { _ in SessionTestServer.post(31, in: 5) }
        model.submitMessage()
        try await server.wait("sent") { model.sessionNotices.isEmpty }
    }
    func testAnUnsentReplyDoesNotOpenItsConversationLongAfterwards() async throws {
        let model = try await start()
        model.liveStatus = .reconnecting
        model.replyFromNotification(try destination(model, thread: 5), text: "Later")
        model.replyFromNotification(try destination(model), text: "Newer")
        model.keepUnsentNotificationReplies(UUID())
        XCTAssertTrue(model.drafts.isEmpty && model.threadDrafts.isEmpty, "A timer keeps only its own reply")
        model.keepUnsentNotificationReplies()
        XCTAssertEqual(model.threadDrafts[5], "Later"); XCTAssertEqual(model.drafts[24], "Newer")
        XCTAssertEqual(model.threadDraftChannelIDs[5], 24)
        XCTAssertNil(model.notificationRouting.pending); XCTAssertEqual(model.selection, 23)
        XCTAssertEqual(Set(model.visibleNotices.compactMap { $0.reply?.threadID }), [5])
        XCTAssertEqual(model.visibleNotices.compactMap(\.reply).count, 2)
    }
    func testAThreadReplyOnItsWayIsAlreadyASavedDraft() async throws {
        let store = NativeDraftStore(), model = try await start(draftStore: store)
        server.holds = { call, _ in call == "SYNO.Chat.Post.create" }
        defer { server.holds = nil }
        model.replyFromNotification(try destination(model, thread: 5), text: "On my way")
        model.flushRecoverableDrafts()
        let scope = try XCTUnwrap(store.scope), saved = try store.activate(scope: scope)
        XCTAssertEqual(saved.map(\.text), ["On my way"]); XCTAssertEqual(saved.first?.rootID, 5); XCTAssertEqual(saved.first?.channelID, 24)
    }
    func testAReplyWaitingForSignInIsADraftAfterQuitting() async throws {
        let store = NativeDraftStore(), first = try await start(draftStore: store), open = ["nativeEncrypted": "0"]
        let plain = try destination(first, more: open), secret = try destination(first, channel: 5)
        let scope = plain.accountScope
        first.drafts[24] = "Older"; first.flushRecoverableDrafts(); store.deactivate()
        let waiting = server.model(draftStore: store)
        waiting.replyFromNotification(plain, text: "On my way")
        waiting.replyFromNotification(secret, text: "Secret")
        XCTAssertTrue(waiting.notificationReplyWaits)
        waiting.prepareForTermination()
        let saved = try store.activate(scope: scope)
        XCTAssertEqual(saved.map(\.text), ["On my way\nOlder"], "Text of a conversation that may be encrypted is not written")
    }
}
