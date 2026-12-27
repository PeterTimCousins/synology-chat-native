import AVFoundation
import XCTest
@testable import SynologyChatNative

/// Refreshing at the end of a conversation or thread, list reads that overlap an action, and sounds behind another player.
@MainActor final class ReviewSyncTests: XCTestCase {
    private var server = SessionTestServer()
    private var networkChanged: (() -> Void)?

    override func setUp() async throws { ReviewRouteProtocol.reset() }

    private func row(_ id: Int, thread: Int = 0, text: String? = nil, edited: Int = 0) -> [String: Any] {
        SessionTestServer.post(id, in: 23, thread: thread).merging(["message": text ?? "Message \(id)", "update_at": edited]) { $1 }
    }
    private func recording(_ id: Int, thread: Int = 0) -> [String: Any] {
        row(id, thread: thread).merging(["type": "file", "file_props": ["name": "recording-\(id).wav", "is_image": false] as [String: Any]]) { $1 }
    }
    /// The server's own way to answer: rows before and after an anchor, or the newest ones.
    private func page(_ fields: [String: String]) -> [String: Any]? {
        let channel = Int(fields["channel_id"] ?? "") ?? 0, thread = Int(fields["thread_id"] ?? "") ?? 0
        func id(_ row: [String: Any]) -> Int { row["post_id"] as! Int }
        let rows = (server.posts[channel] ?? []).filter { ($0["thread_id"] as? Int ?? 0) == thread }.sorted { id($0) < id($1) }
        let before = Int(fields["prev_count"] ?? "") ?? 30, after = Int(fields["next_count"] ?? "") ?? 0
        guard let anchor = fields["post_id"].flatMap(Int.init) else { return ["posts": Array(rows.suffix(before))] }
        return ["posts": Array(rows.filter { id($0) < anchor }.suffix(before)) + rows.filter { id($0) == anchor } + Array(rows.filter { id($0) > anchor }.prefix(after))]
    }
    private func start() async throws -> NativeChatPreviewModel {
        server.answers["SYNO.Chat.Post.list"] = { [weak self] in self?.page($0) }
        server.extraAPIs = ["SYNO.Chat.Post.File"]
        let model = server.model()
        addTeardownBlock { @MainActor [server] in server.holds = nil; model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func live(_ model: NativeChatPreviewModel, _ name: String, _ payload: [String: ChatJSON]) {
        model.handleLiveEvent(.init(name: name, payload: .object(payload)))
    }
    private func see(_ id: Int64, atBottom: Bool = true, in model: NativeChatPreviewModel) {
        model.noteTimelineViewport(postID: id, atBottom: atBottom, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
    }
    private func seeReply(_ id: Int64, atBottom: Bool = true, in model: NativeChatPreviewModel) {
        model.noteThreadViewport(postID: id, atBottom: atBottom, token: model.nativeThreadViewportToken, account: model.accountGeneration, channelID: 23, rootID: 1)
    }
    private func refresh(_ model: NativeChatPreviewModel) async {
        model.loadSelection(preservingThread: true, preservingViewport: true); await model.historyTask?.value
    }

    // MARK: The end of a conversation

    func testRowsOnScreenInATallWindowStayAndAreChecked() async throws {
        server.posts[23] = (1...90).map { row($0) }
        let model = try await start()
        await model.loadOlder()
        XCTAssertEqual(model.posts.first?.id, 31)
        see(40, in: model)
        server.posts[23]![44] = row(45, text: "Edited", edited: 9_000)
        await refresh(model)
        XCTAssertEqual(model.posts.map(\.id), Array(31...90)); XCTAssertTrue(model.canLoadOlder)
        XCTAssertEqual(model.posts.first { $0.id == 45 }?.message, "Edited")
        // A message that was deleted meanwhile goes away, also when it was the first of all.
        server.posts[23] = (32...90).map { row($0) }
        see(31, in: model)
        await refresh(model)
        XCTAssertEqual(model.posts.map(\.id), Array(32...90)); XCTAssertFalse(model.canLoadOlder)
    }
    func testRowsOnScreenStayWhenOnlyTheNewestPageCanBeRead() async throws {
        server.posts[23] = (1...90).map { row($0) }
        let model = try await start()
        await model.loadOlder()
        see(40, in: model)
        server.answers["SYNO.Chat.Post.list"] = { [weak self] in $0["post_id"] == nil ? self?.page($0) : ["posts": "unreadable"] }
        await refresh(model)
        XCTAssertEqual(model.posts.map(\.id), Array(40...90)); XCTAssertTrue(model.canLoadOlder)
    }
    func testAnOlderMessageThatChangesDuringTheRefreshLeavesNoHole() async throws {
        server.posts[23] = (1...90).map { row($0) }
        let model = try await start()
        await model.loadOlder(); await model.loadOlder()
        XCTAssertEqual(model.posts.count, 90)
        see(90, in: model)
        // So many new ones that the refresh takes several reads, during which the old message changes.
        server.posts[23]! += (91...350).map { row($0) }
        server.posts[23]![19] = row(20, text: "Edited", edited: 9_000)
        var reads: [String] = []
        server.answers["SYNO.Chat.Post.list"] = { [weak self, weak model] fields in
            reads.append(fields["post_id"] ?? "newest")
            if reads.count == 1, let model { self?.live(model, "client.post.update", ["channel_id": .integer(23), "post_id": .integer(20)]) }
            return self?.page(fields)
        }
        await refresh(model)
        XCTAssertEqual(reads.count, 10); XCTAssertNotEqual(reads.last, "20", "The change arrives during the refresh")
        XCTAssertEqual(model.posts.map(\.id), Array(81...350)); XCTAssertTrue(model.canLoadOlder)
    }

    // MARK: Threads

    private func openThread(replies last: Int, sounding: Int? = nil) async throws -> NativeChatPreviewModel {
        server.posts[23] = [row(1)] + (2...last).map { $0 == sounding ? recording($0, thread: 1) : row($0, thread: 1) }
        let model = try await start()
        await model.openThread(try XCTUnwrap(model.posts.first))
        await model.loadOlderReplies()
        return model
    }
    #if DEBUG
    func testAThreadKeepsWhatIsOnScreenOrSounding() async throws {
        let model = try await openThread(replies: 91, sounding: 35)
        XCTAssertEqual(model.replies.map(\.id), Array(32...91))
        seeReply(50, in: model)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id), Array(32...91), "One more page covers the screen")
        seeReply(85, in: model)
        let wave = NativeSyntheticMedia.wave()
        server.files[35] = Data(wave.prefix(44)) + Data(repeating: 0, count: wave.count - 44)
        let reply = try XCTUnwrap(model.replies.first { $0.id == 35 }), owner = UUID()
        model.openInlineAudio(reply, ownerID: owner); await model.documentPreviewTask?.value
        XCTAssertNil(model.documentPreviewError); XCTAssertEqual(model.playingInlineAudioPostIDs, [35])
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id), Array(35...91))
        model.closeInlineAudio(postID: 35, ownerID: owner)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id), Array(62...91), "Otherwise older replies are read again on the way up")
        XCTAssertTrue(model.canLoadOlderReplies)
    }
    #endif
    func testAThreadThatMissedVeryMuchContinuesAtTheKnownReplies() async throws {
        let model = try await openThread(replies: 40)
        seeReply(30, in: model)
        server.posts[23]! += (41...500).map { row($0, thread: 1) }
        model.resyncAfterConnection()
        XCTAssertTrue(model.threadIncomplete)
        await model.historyTask?.value
        XCTAssertFalse(model.threadIncomplete); XCTAssertNil(model.error)
        XCTAssertEqual(model.replies.map(\.id), Array(2...55))
        XCTAssertTrue(model.threadViewingContext); XCTAssertTrue(model.canLoadNewerReplies); XCTAssertNil(model.threadContextIssue)
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        XCTAssertNil(model.visibleLocation(inThread: true), "Nothing is read before it was shown")
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id), Array(2...85))
        await model.returnToLatestThreadReplies(reader: model.nativeThreadViewportToken)
        XCTAssertEqual(model.replies.map(\.id), Array(471...500)); XCTAssertFalse(model.threadViewingContext)
    }
    func testAReplySentDuringAVeryLongRefreshStaysInView() async throws {
        let model = try await openThread(replies: 40)
        seeReply(30, in: model)
        server.posts[23]! += (41...500).map { row($0, thread: 1) }
        let sent = SessionTestServer.post(501, in: 23, thread: 1).merging(["creator_id": 10, "message": "Mine"]) { $1 }
        let own = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: sent))
        var reads = 0
        server.answers["SYNO.Chat.Post.list"] = { [weak self, unowned model] fields in
            defer { reads += 1 }
            // The synthetic server answers one call at a time, so the sent reply arrives with one of the reads.
            if reads == 4 { self?.server.posts[23]?.append(sent); model.replies.append(own) }
            return self?.page(fields)
        }
        await model.refreshOpenThreadPreservingReader()
        XCTAssertGreaterThan(reads, 5)
        try await server.wait("newest replies") { !model.loadingThread && !model.threadViewingContext }
        XCTAssertEqual(model.replies.last?.id, 501)
    }
    func testAReaderInTheNewestRepliesStaysThereAfterMissingVeryMuch() async throws {
        let model = try await openThread(replies: 40)
        server.posts[23]! += (41...499).map { row($0, thread: 1) }
        server.refusals["SYNO.Chat.Post.list"] = 400
        model.resyncAfterConnection(); await model.historyTask?.value
        XCTAssertTrue(model.threadIncomplete)
        server.refusals = [:]
        server.posts[23]!.append(row(500, thread: 1))
        live(model, "client.post.create", ["channel_id": .integer(23), "post_id": .integer(500), "thread_id": .integer(1)])
        try await server.wait("live reply") { model.replies.last?.id == 500 }
        seeReply(500, in: model)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertFalse(model.threadIncomplete); XCTAssertFalse(model.threadViewingContext); XCTAssertTrue(model.canLoadOlderReplies)
        let first = try XCTUnwrap(model.replies.first?.id)
        XCTAssertGreaterThan(first, 40); XCTAssertEqual(model.replies.map(\.id), Array(first...500))
    }

    func testSendingInOlderRepliesKeepsAHeldNotification() async throws {
        let model = try await openThread(replies: 40)
        await model.openThread(try XCTUnwrap(model.posts.first), around: 5)
        XCTAssertTrue(model.threadViewingContext)
        model.liveStatus = .reconnecting
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": "24", "nativePostID": "900", "nativeThreadID": "", "nativeEncrypted": "0"])))
        model.replyDraft = "Mine"
        model.liveStatus = .live; model.resyncAfterConnection(); await model.historyTask?.value; try await server.settle()
        XCTAssertTrue(model.notificationAwaitsReader); XCTAssertTrue(model.threadViewingContext)
        await model.returnToLatestThreadReplies(reader: model.nativeThreadViewportToken)
        XCTAssertFalse(model.threadViewingContext); XCTAssertTrue(model.notificationAwaitsReader)
    }

    // MARK: Events and lists

    func testAnUpdateThatTakesOverTheReadOfANewMessageStillReportsTheGap() async throws {
        let usual = ChatReadReceiptRetry.arrivalDelays; ChatReadReceiptRetry.arrivalDelays = [0.05, 0.05]; defer { ChatReadReceiptRetry.arrivalDelays = usual }
        server.posts[23] = [row(1), row(2)]
        let model = try await start()
        server.unreachable = true
        for name in ["client.post.create", "client.post.update"] { live(model, name, ["channel_id": .integer(23), "post_id": .integer(3)]) }
        try await server.wait("reported") { model.error != nil }
        XCTAssertTrue(model.refreshFailed); XCTAssertTrue(model.holdsReadMarks)
        // A change to a message that is already shown leaves no gap.
        server.unreachable = false
        await refresh(model); XCTAssertFalse(model.refreshFailed)
        server.unreachable = true
        live(model, "client.post.update", ["channel_id": .integer(23), "post_id": .integer(2)])
        try await server.wait("told") { model.error != nil }
        XCTAssertFalse(model.refreshFailed)
    }
    func testAListReadBeforeAConversationWasCreatedDoesNotCloseIt() async throws {
        let model = try await start()
        try await server.settle()
        var reading = false, released = false, lists = 0
        let old = server.channels, new = SessionTestServer.channel(25)
        server.holds = { call, _ in
            guard call == "SYNO.Chat.Channel.list", !released else { return false }
            reading = true; return true
        }
        server.answers["SYNO.Chat.Channel.list"] = { _ in lists += 1; return ["channels": lists == 1 ? old : old + [new]] }
        live(model, "client.channel.update", ["channel_id": .integer(24)])
        try await server.wait("reading") { reading }
        model.channels.append(try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: new)))
        model.selection = 25
        released = true
        try await server.wait("read again") { lists >= 2 }
        try await server.settle()
        XCTAssertEqual(model.selection, 25); XCTAssertTrue(model.channels.contains { $0.id == 25 })
        XCTAssertTrue(model.visibleNotices.isEmpty); XCTAssertEqual(lists, 2)
    }
    func testSigningOutDuringTheBlockedBotsReadLeavesNoConversations() async throws {
        server.channels.append(SessionTestServer.channel(30, type: "chatbot", more: ["creator_id": 77]))
        server.answers["SYNO.Chat.Channel.Chatbot.list_blocked"] = { _ in ["blocked_user_ids": [77]] }
        let model = try await start()
        try await server.settle()
        server.answers["SYNO.Chat.Channel.list"] = { $0["is_joined"] == "false" ? ["channels": [[String: Any]]()] : nil }
        _ = try await model.loadBots()
        XCTAssertEqual(model.blockedBotIDs, [77])
        var reading = false
        server.holds = { call, _ in
            guard call == "SYNO.Chat.Channel.Chatbot.list_blocked" else { return false }
            reading = true; return true
        }
        live(model, "client.channel.update", ["channel_id": .integer(24)])
        try await server.wait("reading") { reading }
        model.signOutLocally(); server.holds = nil
        try await server.settle()
        XCTAssertTrue(model.channels.isEmpty)
    }

    // MARK: Address

    func testAnAddressThatChangesDuringSignInIsUsedForLiveUpdates() async throws {
        SessionTestProtocol.server = server
        let server = self.server, home = URL(string: "https://synthetic-chat.invalid")!, away = URL(string: "https://synthetic-chat.invalid:5443")!
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ReviewRouteProtocol.self, SessionTestProtocol.self]
            return URLSession(configuration: config)
        }
        var ports: [Int] = [], moved = false
        let restore = NativeSessionRestore(watchNetwork: { available in
            self.networkChanged = { available() }
            return { MainActor.assumeIsolated { self.networkChanged = nil } }
        })
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: {
            try ChatAPIClient(session: $0, network: network(), makeAttachmentNetwork: network)
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { request in
                ports.append(request.url?.port ?? 443)
                let socket = SessionTestSocket(greeting: nil)
                server.sockets.append(socket); return socket
            })
        }, notificationDefaults: nil, sessionRestore: restore)
        model.resolveQuickConnect = { _, identity in
            moved = ReviewRouteProtocol.homeIsDead
            return .init(baseURL: moved ? away : home, quickConnectIdentity: identity)
        }
        addTeardownBlock { @MainActor in ReviewRouteProtocol.answerVersion(); model.signOutLocally() }
        let signIn = Task { await model.connect(using: .init(session: .init(baseURL: home, sid: "synthetic", synoToken: "synthetic"), username: "synthetic",
            importedFromOfficialApp: false, connectionAddress: "synthetic-nas", serverIdentity: ReviewRouteProtocol.identity)) }
        try await server.wait("version is read") { ReviewRouteProtocol.versionWaits && model.connected }
        ReviewRouteProtocol.homeIsDead = true
        try XCTUnwrap(networkChanged)()
        try await server.wait("moved") { moved }
        try await Task.sleep(nanoseconds: 100_000_000)
        ReviewRouteProtocol.answerVersion()
        _ = await signIn.value
        try await server.wait("live") { model.liveStatus == .live }
        XCTAssertEqual(ports, [5443])
    }

    // MARK: Sound

    func testExpandingARecordingStopsTheOneThatIsStillLoading() async throws {
        server.posts[23] = [recording(1), recording(2)]
        let model = try await start(), owners = [UUID(), UUID()]
        server.holds = { call, _ in call == "SYNO.Chat.Post.File.get" }
        for (post, owner) in zip(model.posts, owners) { model.openInlineAudio(post, ownerID: owner) }
        let first = try XCTUnwrap(model.inlineRecording(postID: 1, ownerID: owners[0])), second = try XCTUnwrap(model.inlineRecording(postID: 2, ownerID: owners[1]))
        XCTAssertTrue(second.retryState.shouldPlay)
        model.expandInlineAudio(first)
        XCTAssertTrue(model.documentPreviewIsPresented)
        XCTAssertFalse(second.retryState.shouldPlay)
    }
    #if DEBUG
    func testAVideoStartedAgainWithItsOwnControlsKeepsItsPlaceAfterAFailure() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("review-sync-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await NativeSyntheticMedia.video(to: file)
        let playback = try await NativeMediaPlayback.load(Data(contentsOf: file), kind: .video, filename: "synthetic.mp4")
        defer { playback.dispose() }
        let ended = expectation(forNotification: .AVPlayerItemDidPlayToEndTime, object: playback.player.currentItem)
        await playback.player.seek(to: CMTime(seconds: playback.duration - 0.2, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        playback.player.play()
        await fulfillment(of: [ended], timeout: 5)
        try await Task.sleep(nanoseconds: 100_000_000)
        await playback.player.seek(to: CMTime(seconds: 1, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        playback.reportFailure()
        XCTAssertEqual(playback.retryState.position, 1, accuracy: 0.1)
    }
    #endif
}

/// Answers the question which server an address leads to, and lets the first address stop answering.
private final class ReviewRouteProtocol: URLProtocol {
    static let identity = "synthetic-identity"
    private static let lock = NSLock()
    private static var dead = false, waiting: ReviewRouteProtocol?
    static var homeIsDead: Bool { get { lock.withLock { dead } } set { lock.withLock { dead = newValue } } }
    static var versionWaits: Bool { lock.withLock { waiting != nil } }
    static func reset() { lock.withLock { dead = false; waiting = nil } }
    static func answerVersion() {
        let request = lock.withLock { () -> ReviewRouteProtocol? in defer { waiting = nil }; return waiting }
        request?.finish(#"{"libs.skip.js":{"SYNO.SDS.Chat.SocketIO":{"version":"1.0"}}}"#)
    }
    override class func canInit(with request: URLRequest) -> Bool {
        homeIsDead && (request.url?.port ?? 443) == 443 || ["pingpong.cgi", "config"].contains(request.url?.lastPathComponent)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard !Self.homeIsDead || (request.url?.port ?? 443) != 443 else { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        if request.url?.lastPathComponent == "config" { Self.lock.withLock { Self.waiting = self }; return }
        finish(#"{"success":true,"ezid":"synthetic-identity"}"#)
    }
    private func finish(_ text: String) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
