import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// A conversation with unread messages opens where the reader stopped, in both timeline readers.
@MainActor final class NativeUnreadOpeningTests: XCTestCase {
    private static let start = 1_798_000_000_000
    static func time(_ id: Int) -> Int { start + id * 60_000 }

    /// Answers message pages the way the server does, and keeps the last-viewed time.
    @MainActor final class Server {
        let session = SessionTestServer()
        var rows: [Int: [[String: Any]]] = [:]
        var pages: [[String: String]] = []
        var views: [Int] = []
        /// Replaces the answer to a read by time.
        var aroundViewTime: (([[String: Any]]) -> [String: Any])?
        var sent: [[String: Any]] = []

        init(count: Int, viewed: Int, unread: Int? = nil, text: (Int) -> String = { "Message \($0)" }) {
            session.users.append(["user_id": 11, "username": "ann", "nickname": "Ann", "type": "human", "human_type": "dsm"])
            session.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
                                SessionTestServer.channel(23, more: ["name": "design-review", "unread": unread ?? count - viewed,
                                                                     "last_view_at": NativeUnreadOpeningTests.time(viewed)]),
                                SessionTestServer.channel(24)]
            rows[23] = (1...count).map { row($0, text: text($0)) }
            session.answers["SYNO.Chat.Post.list"] = { [unowned self] in self.page($0) }
            for method in ["enter", "leave"] { session.answers["SYNO.Chat.Channel." + method] = { _ in [:] } }
            session.answers["SYNO.Chat.Channel.view"] = { [unowned self] fields in
                self.views.append(Int(fields["last_view_at"] ?? "") ?? 0)
                self.set(["unread": 0, "last_view_at": self.views.last!]); return [:]
            }
            session.answers["SYNO.Chat.Post.create"] = { [unowned self] fields in
                let thread = Int(fields["thread_id"] ?? "") ?? 0
                let id = (self.rows[23]!.map { $0["post_id"] as! Int }.max() ?? 0) + 1
                let post = self.row(id, creator: 10, text: "Mine", thread: thread)
                self.rows[23]!.append(post); self.sent.append(post); return post
            }
        }
        func row(_ id: Int, creator: Int = 11, text: String, thread: Int = 0, replies: Int = 0) -> [String: Any] {
            SessionTestServer.post(id, in: 23, thread: thread, replies: replies)
                .merging(["creator_id": creator, "message": text, "create_at": NativeUnreadOpeningTests.time(id)]) { _, new in new }
        }
        func set(_ values: [String: Any]) {
            let index = session.channels.firstIndex { $0["channel_id"] as? Int == 23 }!
            session.channels[index].merge(values) { _, new in new }
        }
        private func page(_ fields: [String: String]) -> [String: Any]? {
            pages.append(fields)
            let thread = Int(fields["thread_id"] ?? "") ?? 0
            let all = (rows[Int(fields["channel_id"] ?? "") ?? 0] ?? []).filter { ($0["thread_id"] as? Int ?? 0) == thread }
            let previous = Int(fields["prev_count"] ?? "") ?? 0, next = Int(fields["next_count"] ?? "") ?? 0
            func id(_ row: [String: Any]) -> Int { row["post_id"] as! Int }
            func at(_ row: [String: Any]) -> Int { row["create_at"] as! Int }
            func around(_ before: (([String: Any]) -> Bool), _ after: (([String: Any]) -> Bool)) -> [[String: Any]] {
                all.filter(before).suffix(previous) + all.filter { !before($0) && !after($0) } + all.filter(after).prefix(next)
            }
            if let anchor = fields["post_id"].flatMap({ Int($0) }) { return ["posts": around({ id($0) < anchor }, { id($0) > anchor })] }
            if let viewed = fields["create_at"].flatMap({ Int($0) }) {
                let result = around({ at($0) < viewed }, { at($0) > viewed })
                return aroundViewTime?(result) ?? ["posts": result]
            }
            return ["posts": Array(all.suffix(previous))]
        }
        var readsByTime: [[String: String]] { pages.filter { $0["create_at"] != nil } }
    }

    private func open(_ server: Server) async throws -> NativeChatPreviewModel {
        let model = server.session.model()
        await server.session.connect(model)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        try await server.session.wait("live") { model.liveStatus == .live }
        server.pages = []
        model.selection = 23
        model.loadSelection()
        await model.historyTask?.value
        return model
    }
    private func ids(_ model: NativeChatPreviewModel) -> [Int] { model.posts.map { Int($0.id) } }

    // MARK: The page

    func testManyUnreadMessagesLoadAroundTheLastVisitAndAreNotMarkedRead() async throws {
        let server = Server(count: 200, viewed: 100), model = try await open(server)
        XCTAssertEqual(server.pages.count, 1)
        let request = try XCTUnwrap(server.readsByTime.first)
        XCTAssertEqual(request["create_at"], String(Self.time(100)))
        XCTAssertEqual([request["prev_count"], request["next_count"], request["post_id"]], ["30", "30", nil])
        XCTAssertEqual(ids(model), Array(70...130))
        XCTAssertEqual(model.newMessagesPostID, 101)
        XCTAssertEqual(model.scrollPostID, 101)
        XCTAssertTrue(model.canLoadOlder); XCTAssertTrue(model.canLoadNewer)
        XCTAssertTrue(model.openedAtUnread); XCTAssertTrue(model.pageEndsEarly)
        XCTAssertFalse(model.viewingMessageContext, "This is the ordinary conversation, not a linked message")
        XCTAssertEqual(model.newMessageCount, 100)

        // The end of this page is not the end of the conversation.
        model.noteTimelineViewport(postID: 120, atBottom: true, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        model.updateReadingVisibility(active: true, atBottom: true)
        try await server.session.settle()
        XCTAssertEqual(server.views, [])

        for end in [160, 190, 200] {
            await model.loadNewer()
            XCTAssertEqual(ids(model), Array(70...end))
            XCTAssertEqual(model.pageEndsEarly, end < 200)
        }
        XCTAssertEqual(model.newMessagesPostID, 101)
        model.noteTimelineViewport(postID: 190, atBottom: true, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        model.updateReadingVisibility(active: true, atBottom: true)
        try await server.session.wait("read") { server.views == [Self.time(200)] }
        XCTAssertEqual(model.newMessageCount, 0)
    }

    func testFewUnreadMessagesLoadToTheEndAndWaitForThePageToBeInPlace() async throws {
        let server = Server(count: 50, viewed: 45), model = try await open(server)
        XCTAssertEqual(ids(model), Array(15...50))
        XCTAssertFalse(model.pageEndsEarly)
        XCTAssertEqual(model.scrollPostID, 46)
        XCTAssertEqual(model.newMessageCount, 5)
        // The empty reader was "at the bottom" before these messages arrived.
        model.updateReadingVisibility(active: true, atBottom: true)
        try await server.session.settle()
        XCTAssertEqual(server.views, [])
        model.noteTimelineViewport(postID: 40, atBottom: true, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        model.updateReadingVisibility(active: true, atBottom: true)
        try await server.session.wait("read") { server.views == [Self.time(50)] }
    }

    func testConversationsWithoutAUsableUnreadPositionOpenAtTheLatestMessage() async throws {
        for (viewed, unread) in [(NSNull(), 5), (-1, 5), (Self.time(45), 0)] as [(Any, Int)] {
            let server = Server(count: 50, viewed: 45)
            server.set(["last_view_at": viewed, "unread": unread])
            let model = try await open(server)
            XCTAssertTrue(server.readsByTime.isEmpty)
            XCTAssertEqual(ids(model), Array(21...50))
            XCTAssertNil(model.scrollPostID); XCTAssertFalse(model.openedAtUnread)
            model.signOutLocally()
        }
    }

    func testUnusableAnswerFallsBackToTheLatestPage() async throws {
        let refusals: [(String, ([[String: Any]]) -> [String: Any])] = [
            ("not a page", { _ in ["unexpected": true] }),
            ("nothing", { _ in ["posts": [Any]()] }),
            ("only seen messages", { ["posts": Array($0.prefix(20))] }),
            ("only a full page of new messages", { ["posts": Array($0.suffix(30))] }),
            ("another conversation", { ["posts": $0.map { $0.merging(["channel_id": 24]) { _, new in new } }] })
        ]
        for (name, answer) in refusals {
            let server = Server(count: 200, viewed: 100)
            server.aroundViewTime = answer
            let model = try await open(server)
            XCTAssertEqual(ids(model), Array(171...200), name)
            XCTAssertNil(model.scrollPostID, name); XCTAssertNil(model.error, name)
            XCTAssertFalse(model.pageEndsEarly, name)
            model.updateReadingVisibility(active: true, atBottom: true)
            // The line still appears once the older unread messages are loaded.
            for _ in 0..<3 { await model.loadOlder() }
            XCTAssertEqual(model.newMessagesPostID, 101, name)
            model.signOutLocally()
        }
    }

    func testShortPageThatMissesKnownUnreadMessagesKeepsForwardPagingAvailable() async throws {
        let server = Server(count: 50, viewed: 30)
        server.aroundViewTime = { ["posts": Array($0.dropLast(5))] }
        let model = try await open(server)
        XCTAssertEqual(ids(model), Array(1...45))
        XCTAssertTrue(model.pageEndsEarly)
        await model.checkNewerMessages(reader: model.historyViewportToken, after: 45)
        XCTAssertTrue(model.pageEndsEarly)
        await model.loadNewer()
        XCTAssertEqual(ids(model), Array(1...50)); XCTAssertFalse(model.pageEndsEarly)
    }

    // MARK: Staying in place

    func testReconnectAndRefreshKeepTheUnreadPage() async throws {
        let server = Server(count: 200, viewed: 100), model = try await open(server)
        let token = model.historyViewportToken
        for moved in [false, true] {
            if moved { model.noteTimelineViewport(postID: 95, atBottom: false, token: token, account: model.accountGeneration, channelID: 23) }
            server.pages = []
            if moved { model.refreshMessages() } else { model.resyncAfterConnection() }
            await model.historyTask?.value
            XCTAssertEqual(server.pages.first?["post_id"], moved ? "95" : "101")
            XCTAssertTrue(server.pages.allSatisfy { $0["post_id"] != nil }, "The latest page would leave a gap")
            XCTAssertEqual(ids(model), Array(70...130))
            XCTAssertEqual(model.historyViewportToken, token)
            XCTAssertTrue(model.pageEndsEarly); XCTAssertEqual(model.newMessagesPostID, 101)
        }
    }

    func testArrivalsWaitBelowTheUnreadPageAndAreCountedInTheOrdinaryOne() async throws {
        let server = Server(count: 200, viewed: 100), model = try await open(server)
        func arrive(_ id: Int) async throws {
            server.rows[23]!.append(server.row(id, text: "New \(id)"))
            let unread = server.session.channels.first { $0["channel_id"] as? Int == 23 }!["unread"] as! Int
            server.set(["unread": unread + 1])
            let loaded = model.posts.count, partial = model.pageEndsEarly
            model.handleLiveEvent(.init(name: "client.post.create", payload: .object(["channel_id": .integer(23), "post_id": .integer(Int64(id))])))
            try await server.session.wait("arrival") {
                model.selectedChannel?.unread == unread + 1 && model.eventTasks.isEmpty && (partial || model.posts.count == loaded + 1)
            }
        }
        try await arrive(201)
        XCTAssertEqual(ids(model), Array(70...130)); XCTAssertEqual(model.newMessageCount, 101)

        model.showLatestMessages(); await model.historyTask?.value
        XCTAssertEqual(ids(model), Array(172...201)); XCTAssertFalse(model.pageEndsEarly)
        model.updateReadingVisibility(active: true, atBottom: true)
        XCTAssertEqual(model.newMessageCount, 0)
        try await server.session.wait("read") { server.views == [Self.time(201)] && model.selectedChannel?.unread == 0 }

        // Scrolled up: other people's messages count, the reader's own do not.
        model.updateReadingVisibility(active: true, atBottom: false)
        try await arrive(202)
        XCTAssertEqual(model.newMessageCount, 1)
        let requests = server.pages.count
        let revision = model.latestHistoryScrollRevision
        model.showLatestMessages()
        XCTAssertNotEqual(model.latestHistoryScrollRevision, revision)
        XCTAssertEqual(server.pages.count, requests, "The latest message is already loaded")
        XCTAssertFalse(model.loadingHistory)
    }

    func testSendingFromTheUnreadPageReturnsToTheLatestMessage() async throws {
        let server = Server(count: 200, viewed: 100), model = try await open(server)
        model.draft = "Mine"
        await model.send()
        await model.historyTask?.value
        XCTAssertEqual(server.sent.count, 1)
        XCTAssertEqual(ids(model), Array(172...201))
        XCTAssertFalse(model.pageEndsEarly); XCTAssertNil(model.scrollPostID)

        // From an ordinary page the loaded history stays.
        await model.loadOlder()
        let loaded = ids(model), revision = model.latestHistoryScrollRevision
        model.draft = "Mine"
        await model.send()
        XCTAssertEqual(ids(model), loaded + [202])
        XCTAssertNotEqual(model.latestHistoryScrollRevision, revision)
    }

    func testOwnReplyAsksTheOpenThreadToShowIt() async throws {
        let server = Server(count: 50, viewed: 50), model = try await open(server)
        let root = try XCTUnwrap(model.posts.last)
        await model.openThread(root)
        var shown: [Int64] = []
        let listening = model.ownReplyArrivals.sink { shown.append($0) }
        defer { listening.cancel() }
        model.replyDraft = "Mine"
        await model.sendReply()
        XCTAssertEqual(shown, [50]); XCTAssertEqual(model.replies.map(\.id), [51])
    }

    func testOwnReplyIsShownWhereverTheThreadWasScrolled() async throws {
        for native in [false, true] {
            let server = Server(count: 50, viewed: 50)
            server.rows[23]! += (51...110).map { server.row($0, text: "Reply \($0)", thread: 50) }
            let model = try await open(server)
            await model.openThread(try XCTUnwrap(model.posts.last))
            let thread = NativeThreadView(appearancePreferences: .init(defaults: nil), model: model)
            let host = NSHostingView(rootView: AnyView(native ? thread.usingNativeMessageViewport() : thread))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 680), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close(); model.signOutLocally() }
            let reader = Reader(name: native ? "native" : "standard", model: model, host: host, window: window)
            try await reader.settle()
            try await reader.move(toBottom: false)
            XCTAssertFalse(try reader.atBottom, reader.name)
            model.replyDraft = "Mine"
            await model.sendReply()
            XCTAssertEqual(model.replies.last?.id, 111, reader.name)
            try await reader.settle()
            XCTAssertTrue(try reader.atBottom, reader.name)
        }
    }

    // MARK: Both readers

    @MainActor struct Reader {
        let name: String, model: NativeChatPreviewModel, host: NSView, window: NSWindow
        func views<T: NSView>(_ type: T.Type, in parent: NSView? = nil) -> [T] {
            let parent = parent ?? host
            return ((parent as? T).map { [$0] } ?? []) + parent.subviews.flatMap { views(type, in: $0) }
        }
        var scroll: NSScrollView {
            get throws {
                if let native = views(NativeTimelineScrollView.self).first { return native }
                return try XCTUnwrap(views(NativeTimelineViewport.Observer.self).first?.enclosingScrollView)
            }
        }
        func settle(_ turns: Int = 40) async throws {
            for _ in 0..<turns { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        }
        /// Distance from the top of the view to the message, or nil when it is not mounted.
        func offset(_ id: Int64) throws -> CGFloat? { try frame(id)?.minY }
        /// The place of a message in the view.
        func frame(_ id: Int64) throws -> CGRect? {
            let scroll = try scroll, document = try XCTUnwrap(scroll.documentView)
            return views(NativeTimelineRowMarker.Marker.self, in: document).first { $0.postID == id && $0.bounds.height > 0 }
                .map { $0.convert($0.bounds, to: document).offsetBy(dx: 0, dy: -scroll.documentVisibleRect.minY) }
        }
        var atBottom: Bool {
            get throws {
                let scroll = try scroll
                return NativeScrollVisibility.isAtBottom(content: try XCTUnwrap(scroll.documentView).bounds, visible: scroll.documentVisibleRect, flipped: true)
            }
        }
        func move(toBottom: Bool) async throws {
            let scroll = try scroll
            for _ in 0..<8 {
                let y = toBottom ? scroll.documentView!.bounds.maxY - scroll.documentVisibleRect.height : 0
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
                try await settle(6)
            }
        }
        /// The real window is never key in a test.
        func activate() { views(NativeWindowActivity.Observer.self).forEach { $0.changed?(true) } }
        func save(_ image: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] else { return }
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent(image + "-" + name + ".png"))
        }
    }

    /// Mounts the window first, so the conversation opens the way a click in the sidebar opens it.
    private func read(_ server: Server, _ body: (Reader) async throws -> Void) async throws {
        for name in ["standard", "native", "table"] {
            let model = server.session.model()
            await server.session.connect(model)
            defer { model.signOutLocally() }
            try await server.session.wait("live") { model.liveStatus == .live }
            var view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            if name == "native" { view = view.usingNativeMessageViewport() }
            #if DEBUG
            if name == "table" { view = view.usingNativeTableTimeline() }
            #else
            if name == "table" { continue }
            #endif
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 720), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            let reader = Reader(name: name, model: model, host: host, window: window)
            try await reader.settle(10)
            reader.activate()
            model.selection = 23
            try await server.session.wait("opened") { model.selection == 23 && !model.posts.isEmpty && !model.loadingHistory }
            try await reader.settle()
            let document = try XCTUnwrap(try reader.scroll.documentView)
            XCTAssertEqual(document is NativeVirtualTimeline.Document, name == "native", "\(name) \(type(of: document))")
            #if DEBUG
            XCTAssertEqual(document is NativeTableTimeline.Table, name == "table", "\(name) \(type(of: document))")
            #endif
            try await body(reader)
        }
    }
    /// The line sits about 80 points below the top, directly above its message.
    private func assertAtFirstUnread(_ reader: Reader, _ id: Int64, file: StaticString = #filePath, line: UInt = #line) throws {
        let offset = try XCTUnwrap(try reader.offset(id), reader.name, file: file, line: line)
        XCTAssertGreaterThan(offset, 90, reader.name, file: file, line: line)
        XCTAssertLessThan(offset, 150, reader.name, file: file, line: line)
    }

    func testBothReadersOpenAtTheFirstUnreadMessageAndReadOnlyToTheBottom() async throws {
        for fits in [false, true] {
            let viewed = fits ? 47 : 100, count = fits ? 50 : 125
            let server = Server(count: count, viewed: viewed)
            do {
                try await read(server) { reader in
                    let model = reader.model
                    if fits {
                        XCTAssertTrue(try reader.atBottom, reader.name)
                        try await server.session.wait("read") { server.views.last == Self.time(count) }
                        try reader.save("unread-fits")
                        // Everything was in view, so the reader follows new messages as usual.
                        for id in [count + 1, count + 2, count + 3] {
                            model.posts.append(try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: server.row(id, creator: id % 2 == 0 ? 10 : 11, text: "Later\nSecond line\nThird line"))))
                            try await reader.settle(20)
                            XCTAssertTrue(try reader.atBottom, "\(reader.name) \(id)")
                        }
                    } else {
                        try self.assertAtFirstUnread(reader, 101)
                        XCTAssertFalse(try reader.atBottom, reader.name)
                        XCTAssertEqual(server.views, [], reader.name)
                        try reader.save("unread-opened")
                        try await reader.move(toBottom: true)
                        try await server.session.wait("read") { server.views == [Self.time(count)] }
                        // Reaching the end does not send the reader back to the line.
                        try await reader.settle()
                        XCTAssertTrue(try reader.atBottom, reader.name)
                    }
                    server.views = []
                    server.set(["unread": count - viewed, "last_view_at": Self.time(viewed)])
                }
            }
        }
    }

    func testBothReadersKeepTheirPlaceThroughPagingArrivalsReconnectAndSending() async throws {
        let server = Server(count: 140, viewed: 100)
        try await read(server) { reader in
            let model = reader.model
            defer {
                server.rows[23] = (1...140).map { server.row($0, text: "Message \($0)") }
                server.views = []; server.set(["unread": 40, "last_view_at": Self.time(100)])
            }
            try self.assertAtFirstUnread(reader, 101)
            model.resyncAfterConnection()
            try await reader.settle()
            try self.assertAtFirstUnread(reader, 101)

            // Scrolling to the end of the page asks for the next one, which is held back until the place is known.
            server.session.holds = { _, fields in fields["prev_count"] == "0" && fields["next_count"] == "30" }
            try await reader.move(toBottom: true)
            XCTAssertTrue(try reader.atBottom, reader.name)
            XCTAssertTrue(model.pagingHistory, reader.name)
            XCTAssertEqual(server.views, [], reader.name + " reached the end of the page, not of the conversation")
            try reader.save("unread-page-end")
            let before = try XCTUnwrap(try reader.offset(128), reader.name)
            server.session.holds = nil
            try await server.session.wait("newer") { !model.pageEndsEarly && !model.loadingHistory }
            try await reader.settle()
            XCTAssertEqual(try XCTUnwrap(try reader.offset(128), reader.name), before, accuracy: 2, reader.name)
            XCTAssertEqual(server.views, [], reader.name)

            // The reader's own message is shown wherever they are.
            try await reader.move(toBottom: false)
            XCTAssertFalse(try reader.atBottom, reader.name)
            model.draft = "Mine"
            await model.send()
            try await reader.settle()
            XCTAssertTrue(try reader.atBottom, reader.name)
            XCTAssertNotNil(try reader.offset(141), reader.name)
            try await server.session.wait("read") { server.views.last == Self.time(141) }
        }
    }

    /// Like the official client: a jump that ends at the newest message leaves the reader at the end of the conversation.
    func testAJumpToTheNewestMessageReadsItAndFollowsLaterOnes() async throws {
        let server = Server(count: 160, viewed: 160)
        try await read(server) { reader in
            let model = reader.model
            defer {
                server.rows[23] = (1...160).map { server.row($0, text: "Message \($0)") }
                server.views = []; server.set(["unread": 0, "last_view_at": Self.time(160)])
            }
            model.selection = 24
            try await reader.settle()
            server.rows[23]!.append(server.row(161, text: "The new one"))
            server.set(["unread": 1, "last_view_at": Self.time(160)]); server.views = []
            model.navigateToMessage(channelID: 23, postID: 161)
            try await server.session.wait("read") { server.views.last == Self.time(161) }
            try await reader.settle()
            XCTAssertFalse(model.viewingMessageContext, reader.name)
            XCTAssertFalse(model.pageEndsEarly, reader.name)
            XCTAssertTrue(try reader.atBottom, reader.name)
            XCTAssertEqual(model.posts.last?.id, 161, reader.name)
            for id in 162...164 {
                model.posts.append(try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: server.row(id, text: "Later\nSecond line\nThird line"))))
                try await reader.settle(20)
                XCTAssertTrue(try reader.atBottom, "\(reader.name) \(id)")
            }
        }
    }

    func testAJumpToAnOlderMessageReadsOnlyAtTheEnd() async throws {
        let server = Server(count: 160, viewed: 100)
        try await read(server) { reader in
            let model = reader.model
            defer { server.views = []; server.set(["unread": 60, "last_view_at": Self.time(100)]) }
            model.selection = 24
            try await reader.settle()
            XCTAssertEqual(server.views, [], reader.name)
            model.navigateToMessage(channelID: 23, postID: 110)
            try await server.session.wait("opened") { model.selection == 23 && !model.posts.isEmpty && !model.loadingHistory }
            try await reader.settle()
            XCTAssertTrue(model.viewingMessageContext, reader.name)
            XCTAssertNotNil(try reader.offset(110), reader.name)
            XCTAssertEqual(server.views, [], reader.name)
            // Loading the rest does not count as reading it.
            for _ in 0..<4 where model.pageEndsEarly { await model.loadNewer() }
            XCTAssertEqual(model.posts.last?.id, 160, reader.name)
            try await reader.settle()
            XCTAssertFalse(model.viewingMessageContext, reader.name)
            XCTAssertFalse(try reader.atBottom, reader.name)
            XCTAssertEqual(server.views, [], reader.name + " marked unseen messages as read")
            try await reader.move(toBottom: true)
            try await server.session.wait("read") { server.views.last == Self.time(160) }
        }
    }

    func testTheLastPageIsNotReadBeforeItIsShown() async throws {
        let server = Server(count: 155, viewed: 100)
        try await read(server) { reader in
            let model = reader.model
            defer { server.views = []; server.set(["unread": 55, "last_view_at": Self.time(100)]) }
            server.session.holds = { _, fields in fields["prev_count"] == "0" && fields["next_count"] == "30" }
            try await reader.move(toBottom: true)
            XCTAssertEqual(model.newMessageCount, 55, reader.name)
            server.session.holds = nil
            try await server.session.wait("newer") { !model.pageEndsEarly && !model.loadingHistory }
            try await reader.settle()
            XCTAssertEqual(model.posts.last?.id, 155, reader.name)
            XCTAssertFalse(model.pageEndsEarly, reader.name)
            XCTAssertFalse(try reader.atBottom, reader.name)
            XCTAssertEqual(server.views, [], reader.name)
            XCTAssertGreaterThanOrEqual(model.newMessageCount, 25, reader.name)
            model.selection = 24
            try await reader.settle()
            model.selection = 23
            try await reader.settle()
            XCTAssertTrue(model.openedAtUnread, reader.name)
            XCTAssertNotNil(model.newMessagesPostID, reader.name)
            XCTAssertEqual(server.views, [], reader.name + " marked unseen messages as read")
            // Reaching the end reads the rest.
            for _ in 0..<3 where model.pageEndsEarly { await model.loadNewer() }
            try await reader.settle()
            try await reader.move(toBottom: true)
            try await server.session.wait("read") { server.views.last == Self.time(155) }
            XCTAssertEqual(model.newMessageCount, 0, reader.name)
        }
    }

    func testAShortLastPageIsReadAtItsEnd() async throws {
        for count in [131, 130] {
            let server = Server(count: count, viewed: 100)
            try await read(server) { reader in
                let model = reader.model
                defer { server.views = []; server.set(["unread": count - 100, "last_view_at": Self.time(100)]) }
                try await reader.move(toBottom: true)
                if model.pageEndsEarly { await model.loadNewer() }
                try await reader.settle()
                try await reader.move(toBottom: true)
                try await server.session.wait("read") { server.views.last == Self.time(count) }
            }
        }
    }

    func testMessagesMissedWhileAsleepAreReadOnlyOnceTheyAreShown() async throws {
        for missed in [40, 1] {
            let server = Server(count: 100, viewed: 100)
            try await read(server) { reader in
                let model = reader.model
                defer { server.rows[23] = (1...100).map { server.row($0, text: "Message \($0)") }; server.views = []; server.set(["unread": 0, "last_view_at": Self.time(100)]) }
                XCTAssertTrue(try reader.atBottom, reader.name)
                server.rows[23]! += (101...100 + missed).map { server.row($0, text: "Missed \($0)") }
                server.set(["unread": missed]); server.views = []
                model.resyncAfterConnection()
                await model.historyTask?.value
                try await reader.settle()
                let bottom = try reader.atBottom
                XCTAssertEqual(model.newMessageCount == 0, bottom, "\(reader.name) \(missed)")
                XCTAssertEqual(server.views.isEmpty, !bottom, "\(reader.name) \(missed)")
                try await reader.move(toBottom: true)
                try await server.session.wait("read") { server.views.last == Self.time(100 + missed) }
            }
        }
    }

    /// After a long absence the page ends early instead, which `NativeLongAbsenceTests` covers.
    func testLatestMessagesLoadsThemAfterAFailedRefresh() async throws {
        do {
            let server = Server(count: 50, viewed: 50), model = try await open(server)
            model.noteTimelineViewport(postID: 30, atBottom: false, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
            let last = 55
            server.rows[23]! += (51...last).map { server.row($0, text: "Missed \($0)") }
            server.set(["unread": last - 50])
            let good = server.session.answers["SYNO.Chat.Post.list"]
            server.session.answers["SYNO.Chat.Post.list"] = { _ in ["unexpected": true] }
            model.resyncAfterConnection()
            await model.historyTask?.value
            server.session.answers["SYNO.Chat.Post.list"] = good
            try await server.session.wait("unread") { model.selectedChannel?.unread == last - 50 }
            XCTAssertNotNil(model.error); XCTAssertEqual(ids(model).last, 50)
            XCTAssertEqual(model.newMessageCount, last - 50)
            // Messages are missing before anything that arrives now, so reading must not be reported.
            model.noteTimelineViewport(postID: 50, atBottom: true, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
            server.views = []
            model.updateReadingVisibility(active: true, atBottom: true)
            try await server.session.settle()
            XCTAssertEqual(server.views, [])
            server.pages = []
            model.showLatestMessages()
            await model.historyTask?.value
            XCTAssertFalse(server.pages.isEmpty, "nothing was requested")
            XCTAssertEqual(ids(model).last, last)
            XCTAssertFalse(model.pageEndsEarly)
            XCTAssertFalse(model.refreshFailed)
            model.signOutLocally()
        }
    }
}
