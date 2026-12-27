import AppKit
import Combine
import XCTest
@testable import SynologyChatNative

/// What is shown stays true after sleep, a lost connection, another network, a sign-in and missed or overlapping events.
@MainActor final class SwarmSyncTests: XCTestCase {
    private var server = SessionTestServer()
    private var networkChanged: (() -> Void)?
    private var bag: Set<AnyCancellable> = []

    override func setUp() async throws { RouteTestProtocol.reset() }

    private func row(_ id: Int, in channel: Int = 23, thread: Int = 0, text: String? = nil, edited: Int = 0) -> [String: Any] {
        SessionTestServer.post(id, in: channel, thread: thread).merging(["message": text ?? "Message \(id)", "update_at": edited]) { $1 }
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
    private func start(open channel: Int64? = 23, configure: (NativeChatPreviewModel) -> Void = { _ in }) async throws -> NativeChatPreviewModel {
        server.answers["SYNO.Chat.Post.list"] = { [weak self] in self?.page($0) }
        let model = server.model()
        configure(model)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        if let channel { model.selection = channel; model.loadSelection(); await model.historyTask?.value }
        return model
    }
    private func live(_ model: NativeChatPreviewModel, _ name: String, _ payload: [String: ChatJSON]) {
        model.handleLiveEvent(.init(name: name, payload: .object(payload)))
    }

    // MARK: QuickConnect

    private static let home = URL(string: "https://synthetic-chat.invalid")!, away = URL(string: "https://synthetic-chat.invalid:5443")!

    private func quickConnect(resolve: @escaping () throws -> URL) async throws -> NativeChatPreviewModel {
        SessionTestProtocol.server = server
        let server = self.server
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RouteTestProtocol.self, SessionTestProtocol.self]
            return URLSession(configuration: config)
        }
        let restore = NativeSessionRestore(watchNetwork: { available in
            self.networkChanged = { available() }
            return { MainActor.assumeIsolated { self.networkChanged = nil } }
        })
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: {
            try ChatAPIClient(session: $0, network: network(), makeAttachmentNetwork: network)
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { request in
                RouteTestProtocol.socketPorts.append(request.url?.port ?? 443)
                let socket = SessionTestSocket(greeting: nil)
                server.sockets.append(socket); return socket
            })
        }, notificationDefaults: nil, sessionRestore: restore)
        model.resolveQuickConnect = { name, identity in
            XCTAssertEqual(name, "synthetic-nas"); XCTAssertEqual(identity, RouteTestProtocol.identity)
            return .init(baseURL: try resolve(), quickConnectIdentity: identity)
        }
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await model.connect(using: .init(session: .init(baseURL: Self.home, sid: "synthetic", synoToken: "synthetic"), username: "synthetic",
            importedFromOfficialApp: false, connectionAddress: "synthetic-nas", serverIdentity: RouteTestProtocol.identity))
        try await server.wait("live") { model.liveStatus == .live }
        return model
    }
    func testAnotherNetworkFindsTheSameServerAgainAndKeepsEverythingOpen() async throws {
        var lookups = 0, route = Self.home
        let model = try await quickConnect { lookups += 1; return route }
        model.selection = 23; model.draft = "Unsent words"
        let account = model.accountGeneration, sockets = server.sockets.count
        lookups = 0

        // Another network on which the present address still works needs no lookup.
        try XCTUnwrap(networkChanged)()
        try await server.wait("asked") { RouteTestProtocol.pings > 0 }
        try await server.settle()
        XCTAssertEqual(lookups, 0); XCTAssertEqual(server.sockets.count, sockets)

        RouteTestProtocol.deadPorts = [443]; route = Self.away
        try XCTUnwrap(networkChanged)()
        try await server.wait("moved") { RouteTestProtocol.socketPorts.last == 5443 && model.liveStatus == .live }
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(model.accountGeneration, account, "Moving is not a new sign-in")
        XCTAssertEqual(model.selection, 23); XCTAssertEqual(model.draft, "Unsent words")
        server.posts[24] = [row(7, in: 24)]
        model.selection = 24; model.loadSelection(); await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), [7], "Requests use the new address too")
        XCTAssertNotNil(networkChanged)
    }
    func testReconnectLooksUpTheAddressWhenItNoLongerAnswers() async throws {
        var route = Self.home
        let model = try await quickConnect { route }
        RouteTestProtocol.deadPorts = [443]; route = Self.away
        await model.reconnect()
        try await server.wait("moved") { RouteTestProtocol.socketPorts.last == 5443 && model.liveStatus == .live }
    }
    func testAFailedLookupKeepsTheAddressAndTheConnectionTrying() async throws {
        let model = try await quickConnect { RouteTestProtocol.deadPorts.isEmpty ? Self.home : try { throw ChatQuickConnectError.discovery }() }
        RouteTestProtocol.deadPorts = [443]
        await model.reconnect()
        try await server.settle()
        XCTAssertTrue(model.connected); XCTAssertTrue(RouteTestProtocol.socketPorts.allSatisfy { $0 == 443 })
        model.signOutLocally()
        XCTAssertNil(networkChanged, "Signing out ends the watch")
    }

    // MARK: Live connection

    func testRepeatedFailuresAndWakingAskAboutTheAddressAndAnEndedConnectionStaysEnded() async throws {
        let center = NotificationCenter()
        var greeting: [String] = [], doubts = 0, statuses: [ChatLiveStatus] = []
        let live = ChatLiveConnection(session: .init(baseURL: Self.home, sid: "synthetic", synoToken: "synthetic"), version: "1", makeSocket: { _ in
            let socket = SessionTestSocket(greeting: greeting)
            if greeting.isEmpty { socket.cancel() }
            return socket
        }, sleepNotifications: center, retryDelay: { _ in 0.001 })
        defer { live.stop() }
        live.onRouteDoubt = { doubts += 1 }
        live.onStatus = { statuses.append($0) }
        live.start()
        try await server.wait("doubt") { doubts >= 2 }
        greeting = [#"44{"code":119}"#]
        try await server.wait("refused") { statuses.last == .rejected }
        doubts = 0
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(statuses.last, .rejected, "Sleep does not hide why the connection ended")
        XCTAssertEqual(doubts, 0)
        greeting = ["40", #"42["client.init",{"id":"synthetic"}]"#]
        live.start()
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(doubts, 1)
    }
    func testABusyServerIsTriedAgainWithoutAskingForASignIn() async throws {
        let usual = NativeChatPreviewModel.busyServerRetryDelay
        NativeChatPreviewModel.busyServerRetryDelay = 100_000_000; defer { NativeChatPreviewModel.busyServerRetryDelay = usual }
        let model = try await start(open: nil)
        server.greeting = nil
        server.sockets.last?.push(#"44{"code":414}"#)
        try await server.wait("told") { !model.visibleNotices.isEmpty }
        XCTAssertEqual(model.visibleNotices.map(\.offersSignIn), [false])
        try await server.wait("live again") { model.liveStatus == .live }
        XCTAssertTrue(model.visibleNotices.isEmpty); XCTAssertNil(model.refusedAccount)
    }
    func testAnEndedSignInIsToldByTheFirstRequestThatLearnsIt() async throws {
        let model = try await start()
        server.refusals["SYNO.Chat.Post.list"] = 119
        model.loadSelection(); await model.historyTask?.value
        try await server.wait("told") { model.visibleNotices.contains { $0.offersSignIn } }
        XCTAssertEqual(model.refusedAccount?.session.sid, "synthetic", "It is not offered again as the last session")
        XCTAssertTrue(model.connected, "Text in open boxes stays")
    }

    // MARK: Messages

    private func edit(_ ids: [Int], thread: Int = 0) {
        server.posts[23] = server.posts[23]!.map { old in
            ids.contains(old["post_id"] as! Int) ? row(old["post_id"] as! Int, thread: old["thread_id"] as! Int, text: "Edited", edited: 9_000) : old
        }
    }
    func testAtTheEndOlderRowsAreReadAgainInsteadOfKeepingOldText() async throws {
        server.posts[23] = (1...90).map { row($0) }
        let model = try await start()
        await model.loadOlder()
        XCTAssertEqual(model.posts.count, 60)
        model.noteTimelineViewport(postID: 90, atBottom: true, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        edit([40])
        model.loadSelection(preservingThread: true, preservingViewport: true); await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), Array(61...90)); XCTAssertTrue(model.canLoadOlder)
        await model.loadOlder()
        XCTAssertEqual(model.posts.first { $0.id == 40 }?.message, "Edited")
    }
    func testAReaderFurtherUpKeepsTheRowsAndGetsThemCheckedUpToTheEnd() async throws {
        server.posts[23] = (1...150).map { row($0) }
        let model = try await start()
        await model.loadOlder(); await model.loadOlder(); await model.loadOlder()
        XCTAssertEqual(model.posts.first?.id, 31)
        model.noteTimelineViewport(postID: 50, atBottom: false, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        edit([90]); server.posts[23]!.removeAll { $0["post_id"] as! Int == 100 }
        server.calls = []
        model.loadSelection(preservingThread: true, preservingViewport: true); await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), (31...150).filter { $0 != 100 })
        XCTAssertEqual(model.posts.first { $0.id == 90 }?.message, "Edited")
        XCTAssertLessThanOrEqual(server.calls.filter { $0 == "SYNO.Chat.Post.list" }.count, 7)
    }
    func testAThreadReaderGetsTheRepliesBelowCheckedToo() async throws {
        server.posts[23] = [row(1)] + (2...130).map { row($0, thread: 1) }
        let model = try await start(), root = try XCTUnwrap(model.posts.first)
        await model.openThread(root)
        await model.loadOlderReplies(); await model.loadOlderReplies()
        model.noteThreadViewport(postID: 50, atBottom: false, token: model.nativeThreadViewportToken, account: model.accountGeneration, channelID: 23, rootID: 1)
        edit([80])
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id), Array(35...130))
        XCTAssertEqual(model.replies.first { $0.id == 80 }?.message, "Edited")
    }
    func testAPreparedPageIsForgottenWhenItsMessagesWereArchived() async throws {
        server.posts[24] = [row(7, in: 24)]
        let model = try await start()
        await model.prepareConversation(24)
        XCTAssertTrue(model.keepsRecentPage(24))
        live(model, "client.channel.archive", ["channel_id": .integer(24)])
        XCTAssertFalse(model.keepsRecentPage(24))
    }

    // MARK: Lists

    func testEventsThatKeepComingDoNotKeepTheListFromArriving() async throws {
        let model = try await start()
        server.channels[2] = SessionTestServer.channel(24, more: ["unread": 4])
        for _ in 0..<60 {
            live(model, "client.channel.update", ["channel_id": .integer(24)])
            if model.channels.first(where: { $0.id == 24 })?.unread == 4 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(model.channels.first { $0.id == 24 }?.unread, 4)
        // What changed after a read had begun is read once more.
        server.channels[2] = SessionTestServer.channel(24, more: ["unread": 5])
        live(model, "client.channel.update", ["channel_id": .integer(24)])
        try await server.wait("last") { model.channels.first { $0.id == 24 }?.unread == 5 }
    }
    func testAFailedListOrPeopleReadIsRepeated() async throws {
        let model = try await start { $0.memberReadRetryDelays = [0.05] }
        server.refusals = ["SYNO.Chat.Channel.list": 100, "SYNO.Chat.User.list": 100]
        server.channels[2] = SessionTestServer.channel(24, more: ["unread": 4])
        server.users.append(["user_id": 12, "username": "newcomer", "nickname": "Newcomer", "type": "human", "human_type": "dsm"])
        server.calls = []
        live(model, "client.channel.update", ["channel_id": .integer(24)])
        live(model, "client.user.create", ["user_id": .integer(12)])
        try await server.wait("failed") { server.calls.contains("SYNO.Chat.Channel.list") && server.calls.contains("SYNO.Chat.User.list") }
        server.refusals = [:]
        try await server.wait("list") { model.channels.first { $0.id == 24 }?.unread == 4 }
        try await server.wait("people") { model.names[12] == "Newcomer" }
    }
    func testAConversationThatWasClosedAppearsAgainWhenItIsBack() async throws {
        let model = try await start()
        let kept = server.channels
        for returns in ["join", "reconnect"] {
            server.channels = kept.filter { $0["channel_id"] as! Int != 24 }
            live(model, "client.channel.close", ["channel_id": .integer(24)])
            try await server.wait("gone") { !model.channels.contains { $0.id == 24 } }
            try await server.settle()
            server.channels = kept
            if returns == "join" { live(model, "client.channel.join", ["channel_id": .integer(24), "user_id": .integer(10)]) }
            else { model.resyncAfterConnection() }
            try await server.wait(returns) { model.channels.contains { $0.id == 24 } }
        }
    }
    func testNewKeysForTheAccountReadTheConversationKeysToo() async throws {
        let model = try await start()
        try await server.settle(); server.calls = []
        live(model, "client.user.updatekey", ["user_id": .integer(10)])
        try await server.wait("list") { server.calls.contains("SYNO.Chat.Channel.list") }
    }
    func testComingOnlineDoesNotRestartAnOpenMentionList() async throws {
        let model = try await start()
        let shown = model.mentionDirectoryRevision
        server.calls = []
        live(model, "client.user.activate", ["user_id": .integer(10)])
        XCTAssertEqual(model.mentionDirectoryRevision, shown)
    }

    // MARK: Signing in again

    func testAnUnsavedEditComesBackAfterSigningInAgainToTheSameAccount() async throws {
        server.posts[23] = [row(1)]
        let model = try await start()
        model.beginMessageEditing(owner: UUID(), post: try XCTUnwrap(model.posts.first), unsavedText: { "Half an edit" })
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23
        XCTAssertEqual(model.recoveredThreadEdit?.text, "Half an edit")

        server.users.append(["user_id": 11, "username": "other", "nickname": "Other", "type": "human", "human_type": "dsm"])
        await server.connect(model, username: "other")
        model.selection = 23
        XCTAssertNil(model.recoveredThreadEdit, "Another account never sees it")
    }
    func testAnotherAccountAsksForItsOwnCalendar() async throws {
        let model = try await start()
        model.calendarDetection = true; model.calendarBusy = true
        server.users.append(["user_id": 11, "username": "other", "nickname": "Other", "type": "human", "human_type": "dsm"])
        await server.connect(model, username: "other")
        XCTAssertNil(model.calendarDetection); XCTAssertFalse(model.calendarBusy)
    }

    // MARK: Search and typing

    private func found(_ id: Int, text: String, edited: Int = 0) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row(id, text: text, edited: edited)))
    }
    func testRememberedResultsFollowEditsAndStayUntilTheyAreReadAgain() throws {
        let memory = NativeSearchMemory(), changes = PassthroughSubject<ChatCollectionChange, Never>()
        memory.follow(changes)
        var state = NativeSearchMemory.State()
        state.searched = true; state.pages = ChatMessageSearchResults(rows: [try found(1, text: "Before", edited: 5), try found(2, text: "Other")])
        memory.remember(state, revision: memory.revision)
        changes.send(.init(accountGeneration: 0, channelID: 23, postID: 1, state: .updated(try found(1, text: "After", edited: 6))))
        XCTAssertEqual(memory.state?.pages.rows.map(\.message), ["After", "Other"])
        changes.send(.init(accountGeneration: 0, channelID: 23, postID: 1, state: .updated(try found(1, text: "Old", edited: 4))))
        XCTAssertEqual(memory.state?.pages.rows.first?.message, "After")
        memory.noteChange(of: 9); XCTAssertEqual(memory.state?.needsSearch, false)
        memory.noteChange(of: 2); XCTAssertEqual(memory.state?.needsSearch, true); XCTAssertEqual(memory.state?.keepsRows, true)

        var told: [Bool] = []
        memory.becameStale.sink { told.append($0) }.store(in: &bag)
        memory.markStale(keepingRows: true); XCTAssertEqual(memory.state?.keepsRows, true)
        memory.markStale(); XCTAssertEqual(memory.state?.keepsRows, false)
        memory.markStale(keepingRows: true); XCTAssertEqual(memory.state?.keepsRows, false, "Rows that may be gone do not come back")
        XCTAssertEqual(told, [true, false, true])
    }
    func testTypingInAThreadIsReportedThere() {
        var sent: [ChatTypingReporter.Signal] = []
        let reporter = ChatTypingReporter(interval: 5) { sent.append($0); return true }
        reporter.open(channel: 23, draft: "")
        reporter.edited(channel: 23, thread: 7, text: "", focused: true)
        reporter.edited(channel: 23, thread: 7, text: "a", focused: true)
        reporter.edited(channel: 23, text: "b", focused: true)
        XCTAssertEqual(sent, [.typing(thread: 7), .clear])
        reporter.stop()
    }
}

/// Answers the question which server an address leads to, and lets one address stop answering.
private final class RouteTestProtocol: URLProtocol {
    static let identity = "synthetic-identity"
    private static let lock = NSLock()
    private static var dead: Set<Int> = [], asked = 0, ports: [Int] = []
    static var deadPorts: Set<Int> { get { lock.withLock { dead } } set { lock.withLock { dead = newValue } } }
    static var pings: Int { lock.withLock { asked } }
    static var socketPorts: [Int] { get { lock.withLock { ports } } set { lock.withLock { ports = newValue } } }
    static func reset() { lock.withLock { dead = []; asked = 0; ports = [] } }
    override class func canInit(with request: URLRequest) -> Bool {
        deadPorts.contains(request.url?.port ?? 443) || request.url?.lastPathComponent == "pingpong.cgi"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.lock.withLock { Self.asked += 1 }
        guard !Self.deadPorts.contains(request.url?.port ?? 443) else { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"success":true,"ezid":"synthetic-identity"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
