import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Earlier and newer messages load while scrolling, in every main timeline reader.
@MainActor final class NativeHistoryScrollingTests: XCTestCase {
    typealias Server = NativeUnreadOpeningTests.Server
    typealias Reader = NativeUnreadOpeningTests.Reader

    private static func text(_ id: Int) -> String {
        id % 7 == 0 ? "Message \(id)" + String(repeating: "\nAnother line", count: id % 5 + 1) : "Message \(id)"
    }

    /// Rows whose heights a lazy stack cannot guess from the ones it has measured.
    private static func mixedText(_ id: Int) -> String {
        switch id % 9 {
        case 0: return "Long \(id) " + String(repeating: "several words that wrap around the line in a narrow window ", count: 12)
        case 3: return "Code \(id)\n```\n" + String(repeating: "let value = 1\n", count: 14) + "```"
        case 5: return "Lines \(id)" + String(repeating: "\nmore", count: 9)
        default: return "Message \(id)"
        }
    }

    private func read(_ server: Server, readers: [String] = ["standard", "native", "table"], height: CGFloat = 720,
                      opening location: Int64? = nil, _ body: (Reader) async throws -> Void) async throws {
        for name in readers {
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
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: height), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            let reader = Reader(name: name, model: model, host: host, window: window)
            try await reader.settle(10)
            reader.activate()
            server.pages = []
            if let location { XCTAssertTrue(model.navigateToMessage(channelID: 23, postID: location)) }
            else { model.selection = 23 }
            try await server.session.wait("opened") { model.selection == 23 && !model.posts.isEmpty && !model.loadingHistory }
            try await reader.settle()
            try await body(reader)
        }
    }
    /// Page requests in one direction. The button also asks whether one newer message exists.
    private func older(_ server: Server) -> [[String: String]] { server.pages.filter { $0["post_id"] != nil && $0["next_count"] == "0" } }
    private func newer(_ server: Server) -> [[String: String]] { server.pages.filter { $0["post_id"] != nil && $0["prev_count"] == "0" && $0["next_count"] != "1" } }

    /// The message nearest the middle of the view, which is the one being read.
    private func reading(_ reader: Reader) throws -> (id: Int64, offset: CGFloat) {
        let middle = try reader.scroll.documentVisibleRect.height / 2
        let rows = try reader.model.posts.compactMap { post in try reader.offset(post.id).map { (id: post.id, offset: $0) } }
        return try XCTUnwrap(rows.min { abs($0.offset - middle) < abs($1.offset - middle) }, reader.name)
    }

    // MARK: Older messages

    func testScrollingNearTheTopLoadsOnePageForEachGestureAndKeepsThePlace() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        try await read(server) { reader in
            XCTAssertEqual(server.pages.count, 1, reader.name + " loaded more without being scrolled")
            for page in 1...2 {
                try await reader.gesture(toTop: 420, released: false)
                XCTAssertEqual(self.older(server).count, page - 1, reader.name + " loaded too early")
                try await reader.gesture(toTop: 120, starts: false, released: false)
                try await server.session.wait("page") { self.older(server).count == page }
                let before = try self.reading(reader), count = reader.model.posts.count
                try await reader.settle(20)
                XCTAssertEqual(reader.model.posts.count, count, reader.name + " moved the messages under a held scroll bar")
                XCTAssertEqual(try XCTUnwrap(try reader.offset(before.id)), before.offset, accuracy: 1, reader.name)
                reader.release()
                try await server.session.wait("added") { reader.model.posts.count == count + 30 && !reader.model.loadingHistory }
                try await reader.settle()
                XCTAssertEqual(try XCTUnwrap(try reader.offset(before.id), reader.name), before.offset, accuracy: 4, reader.name)
                XCTAssertEqual(self.older(server).count, page, reader.name + " kept loading")
            }
            XCTAssertEqual(self.older(server).compactMap { $0["post_id"] }, ["171", "141"], reader.name)
            XCTAssertNil(reader.model.error)
        }
    }

    func testHoldingAtTheVeryTopLoadsOnePage() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        try await read(server) { reader in
            try await reader.gesture(toTop: 0, released: false)
            for step in 0..<12 { try await reader.gesture(toTop: step % 2 == 0 ? 40 : 0, starts: false, released: false) }
            XCTAssertEqual(self.older(server).count, 1, reader.name)
            reader.release()
            try await reader.settle()
            XCTAssertEqual(self.older(server).count, 1, reader.name)
            XCTAssertEqual(reader.model.posts.count, 60, reader.name)
            XCTAssertGreaterThan(try reader.scroll.documentVisibleRect.minY, 400, reader.name)
        }
    }

    /// The height of a new page is only an estimate at first. The place is checked after every layout pass.
    func testAPageOfMixedHeightsNeverShowsTheReaderSomewhereElse() async throws {
        for top in [CGFloat(0), 60] {
            let server = Server(count: 200, viewed: 200, text: Self.mixedText)
            try await read(server, readers: ["standard", "native"]) { reader in
                for page in 1...4 {
                    try await reader.gesture(toTop: top, released: false)
                    try await server.session.wait("page") { self.older(server).count == page }
                    try await reader.settle(20)
                    let height = try reader.scroll.documentVisibleRect.height, count = reader.model.posts.count
                    // A message can lose its heading when the one above has the same author. Its other edge then stays put.
                    let before = try reader.model.posts.compactMap { post in try reader.frame(post.id).map { (id: post.id, place: $0) } }
                        .filter { (-200..<height).contains($0.place.minY) }
                    var moved: [CGFloat] = []
                    reader.release()
                    for _ in 0..<60 {
                        reader.host.layoutSubtreeIfNeeded()
                        if reader.model.posts.count > count {
                            moved.append(try before.compactMap { row in try reader.frame(row.id).map { min(abs($0.minY - row.place.minY), abs($0.maxY - row.place.maxY)) } }.min() ?? .infinity)
                        }
                        try await Task.sleep(nanoseconds: 8_000_000)
                    }
                    XCTAssertEqual(reader.model.posts.count, count + 30, reader.name)
                    // The standard reader, which no build shows, shares the 34 points of a lost heading between both edges of the message being read.
                    XCTAssertLessThanOrEqual(moved.max() ?? .infinity, reader.name == "standard" ? 17.5 : 12, "\(reader.name) top \(top) page \(page): \(moved.prefix(6))")
                }
            }
        }
    }

    func testLatestMessagesAnswersWhileAnEarlierPageIsLoading() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        for leaves in [false, true] {
            try await read(server, readers: ["standard", "native"]) { reader in
                defer { server.session.holds = nil }
                server.session.holds = { call, fields in call == "SYNO.Chat.Post.list" && fields["post_id"] != nil }
                try await reader.gesture(toTop: 300); try await reader.gesture(toTop: 60)
                try await server.session.wait("request") { reader.model.pagingHistory }
                XCTAssertFalse(try reader.atBottom, reader.name)
                reader.model.showLatestMessages()
                try await reader.settle(30)
                XCTAssertTrue(reader.model.pagingHistory, reader.name)
                XCTAssertTrue(try reader.atBottom, reader.name + " waited for the page")
                if leaves { try await reader.gesture(toTop: 400) }
                server.session.holds = nil
                try await server.session.wait("added") { reader.model.posts.count == 60 && !reader.model.loadingHistory }
                try await reader.settle()
                XCTAssertEqual(try reader.atBottom, !leaves, reader.name)
            }
        }
    }

    /// A mouse wheel sends single steps, which can also arrive just as the page is added.
    func testWheelStepsWhileThePageArrivesDoNotLoseThePlaceOrLoadAgain() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        try await read(server) { reader in
            defer { server.session.holds = nil }
            server.session.holds = { call, fields in call == "SYNO.Chat.Post.list" && fields["post_id"] != nil }
            try await reader.step(toTop: 300); try await reader.step(toTop: 150)
            try await server.session.wait("request") { reader.model.loadingHistory }
            for top in [90, 60, 30, 0] as [CGFloat] { try await reader.step(toTop: top) }
            XCTAssertEqual(server.pages.filter { $0["post_id"] != nil }.count, 0, "held requests are not answered yet")
            let before = try self.reading(reader)
            server.session.holds = nil
            try await server.session.wait("added") { reader.model.posts.count == 60 }
            for _ in 0..<6 { NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: try reader.scroll); try await reader.settle(1) }
            try await reader.settle()
            XCTAssertEqual(self.older(server).count, 1, reader.name)
            XCTAssertEqual(reader.model.posts.count, 60, reader.name)
            XCTAssertEqual(try XCTUnwrap(try reader.offset(before.id), reader.name), before.offset, accuracy: 60, reader.name)
        }
    }

    func testAFailedPageIsNotRequestedAgainUntilTheButtonIsUsed() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        let good = server.session.answers["SYNO.Chat.Post.list"]
        try await read(server) { reader in
            defer { server.session.answers["SYNO.Chat.Post.list"] = good }
            var failed = 0
            server.session.answers["SYNO.Chat.Post.list"] = { fields in
                guard fields["post_id"] != nil else { return good!(fields) }
                failed += 1; return ["unexpected": true]
            }
            for _ in 0..<4 { try await reader.gesture(toTop: 300); try await reader.gesture(toTop: 40); try await reader.settle(10) }
            XCTAssertEqual(failed, 1, reader.name)
            XCTAssertNotNil(reader.model.error, reader.name)
            XCTAssertEqual(reader.model.posts.count, 30, reader.name)
            server.session.answers["SYNO.Chat.Post.list"] = good
            try await reader.gesture(toTop: 300); try await reader.gesture(toTop: 40)
            XCTAssertEqual(self.older(server).count, 0, reader.name)
            await reader.model.loadOlder()
            XCTAssertNil(reader.model.error, reader.name)
            try await reader.settle()
            try await reader.gesture(toTop: 40)
            try await server.session.wait("resumed") { self.older(server).count == 2 && reader.model.posts.count == 90 }
            try await reader.settle(10)
        }
    }

    func testStartOfHistoryAndShortConversationsStop() async throws {
        for (count, requests) in [(40, 1), (6, 0)] {
            let server = Server(count: count, viewed: count, text: Self.text)
            try await read(server) { reader in
                for _ in 0..<4 { try await reader.gesture(toTop: 60); try await reader.gesture(toTop: 0); try await reader.settle(10) }
                XCTAssertEqual(self.older(server).count, requests, "\(reader.name) \(count)")
                XCTAssertEqual(reader.model.posts.count, count, "\(reader.name) \(count)")
                XCTAssertFalse(reader.model.canLoadOlder, reader.name)
            }
        }
    }

    func testAPageShorterThanTheWindowFillsAndIsRead() async throws {
        let server = Server(count: 300, viewed: 299)
        server.set(["unread": 0])
        try await read(server, height: 2600) { reader in
            defer { server.views = [] }
            try await server.session.wait("filled") { reader.model.posts.count > 30 && !reader.model.loadingHistory }
            try await reader.settle(60)
            let scroll = try reader.scroll
            XCTAssertGreaterThan(scroll.documentView!.bounds.height, scroll.documentVisibleRect.height, reader.name)
            XCTAssertLessThanOrEqual(self.older(server).count, NativeHistoryAutoload.fillLimit, reader.name)
            XCTAssertEqual(reader.model.posts.count, 30 + 30 * self.older(server).count, reader.name)
            XCTAssertTrue(try reader.atBottom, reader.name)
            try await server.session.wait("read") { server.views.last == NativeUnreadOpeningTests.time(300) }
        }
    }

    func testAnUnfilledWindowStopsAfterAFailure() async throws {
        let server = Server(count: 300, viewed: 300)
        let good = server.session.answers["SYNO.Chat.Post.list"]!
        var failed = 0
        server.session.answers["SYNO.Chat.Post.list"] = { fields in
            guard fields["post_id"] != nil else { return good(fields) }
            failed += 1; return ["unexpected": true]
        }
        try await read(server, height: 2600) { reader in
            try await reader.settle(40)
            XCTAssertEqual(failed, 1, reader.name); failed = 0
        }
    }

    func testEditingARowHoldsAutomaticLoading() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        try await read(server) { reader in
            let model = reader.model, owner = UUID()
            try await reader.gesture(toTop: 400)
            model.beginMessageEditing(owner: owner)
            try await reader.gesture(toTop: 40); try await reader.settle(10)
            XCTAssertEqual(self.older(server).count, 0, reader.name)
            model.endMessageEditing(owner: owner)
            try await reader.settle(10)
            try await reader.gesture(toTop: 300); try await reader.gesture(toTop: 40)
            try await server.session.wait("page") { self.older(server).count == 1 && model.posts.count == 60 }
            try await reader.settle(10)
        }
    }

    func testKeyboardPagingLoadsEarlierMessages() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        try await read(server) { reader in
            let scroll = try reader.scroll
            let pages: NativeTimelinePageReader = try XCTUnwrap(scroll as? NativeTimelineScrollView ?? reader.views(NativeTimelineViewport.Observer.self).first)
            for _ in 0..<8 where self.older(server).isEmpty { XCTAssertTrue(pages.pageFromComposer(forward: false)); try await reader.settle(10) }
            XCTAssertEqual(self.older(server).count, 1, reader.name)
            try await reader.settle()
            XCTAssertEqual(reader.model.posts.count, 60, reader.name)
            XCTAssertEqual(self.older(server).count, 1, reader.name)
        }
    }

    func testReadingKeysMoveTheConversationWhenAMessageHasTheKeyboard() async throws {
        let server = Server(count: 60, viewed: 60, text: Self.text)
        try await read(server) { reader in
            let scroll = try reader.scroll, observer = reader.views(NativeTimelineViewport.Observer.self).first
            let press: (NSEvent) -> Bool = (scroll as? NativeTimelineScrollView).map { view in { view.handleReadingKey($0) } } ?? { observer?.handleReadingKey($0) == true }
            let document = try XCTUnwrap(scroll.documentView), window = try XCTUnwrap(scroll.window)
            func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                               characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            }
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20)); field.isEditable = false; field.isSelectable = true
            document.addSubview(field); defer { field.removeFromSuperview() }
            XCTAssertTrue(window.makeFirstResponder(field))
            let start = scroll.documentVisibleRect.minY
            XCTAssertTrue(press(try key(116))); let up = scroll.documentVisibleRect.minY
            XCTAssertNotEqual(up, start, accuracy: 50, reader.name)
            XCTAssertTrue(press(try key(115)))
            XCTAssertFalse(press(try key(116, .shift)), "Selecting text keeps its own keys")
            XCTAssertTrue(press(try key(119)))
            XCTAssertEqual(document.isFlipped ? scroll.documentVisibleRect.maxY - document.bounds.maxY : scroll.documentVisibleRect.minY - document.bounds.minY, 0, accuracy: 2, reader.name)
            field.isEditable = true
            XCTAssertFalse(press(try key(116)), "A field being edited keeps its own keys")
        }
    }

    // MARK: Pages that end early

    func testScrollingDownFromTheUnreadLineLoadsNewerMessagesAndReadsOnlyWhatWasReached() async throws {
        let server = Server(count: 175, viewed: 100, text: Self.text)
        try await read(server) { reader in
            let model = reader.model
            defer { server.views = []; server.set(["unread": 75, "last_view_at": NativeUnreadOpeningTests.time(100)]) }
            XCTAssertEqual(server.pages.count, 1, reader.name + " loaded more without being scrolled")
            for count in [91, 106] {
                try await reader.gesture(toBottom: 100, released: false)
                let before = try self.reading(reader)
                try await server.session.wait("newer") { model.posts.count == count && !model.loadingHistory }
                try await reader.settle(20)
                XCTAssertEqual(try XCTUnwrap(try reader.offset(before.id), reader.name), before.offset, accuracy: 4, reader.name)
                reader.release()
                try await reader.settle(20)
                XCTAssertEqual(model.posts.count, count, reader.name + " loaded twice for one gesture")
                XCTAssertEqual(server.views, [], reader.name + " read messages that were not reached")
            }
            XCTAssertFalse(model.pageEndsEarly, reader.name)
            XCTAssertGreaterThan(model.newMessageCount, 0, reader.name)
            XCTAssertEqual(model.posts.map(\.id), Array(70...175), reader.name)
            for _ in 0..<4 { try await reader.gesture(toBottom: 0) }
            try await server.session.wait("read") { server.views.last == NativeUnreadOpeningTests.time(175) }
        }
    }

    /// SwiftUI can place a quick scroll beyond its last row, where nothing is drawn.
    func testAnEmptyEndReturnsToTheLastMessageAndLoadsTheNextPage() async throws {
        for button in [true, false] {
            let server = Server(count: 235, viewed: 100, text: Self.mixedText)
            try await read(server, readers: ["standard"]) { reader in
                let model = reader.model
                defer { server.views = []; server.set(["unread": 135, "last_view_at": NativeUnreadOpeningTests.time(100)]) }
                if button { await model.loadNewer() } else { try await reader.gesture(toBottom: 0) }
                try await server.session.wait("first") { model.posts.last?.id == 160 && !model.loadingHistory }
                try await reader.settle(60)
                for last in [190, 220, 235, 235] as [Int64] {
                    try await reader.gesture(toBottom: 0)
                    try await server.session.wait("next \(last)") { model.posts.last?.id == last && !model.loadingHistory }
                    try await reader.settle(60)
                    let visible = try reader.scroll.documentVisibleRect
                    let shown = try model.posts.filter { post in try reader.offset(post.id).map { $0 > -20 && $0 < visible.height - 20 } ?? false }
                    XCTAssertFalse(shown.isEmpty, "\(button) \(last)")
                }
                XCTAssertTrue(try reader.atBottom)
                try await server.session.wait("read") { server.views.last == NativeUnreadOpeningTests.time(235) }
            }
        }
    }

    func testSpringingBackFromTheEndStillLoadsWhatLiesBeyondIt() async throws {
        let server = Server(count: 175, viewed: 100), model = server.session.model()
        await server.session.connect(model)
        defer { model.signOutLocally() }
        try await server.session.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        model.noteTimelineViewport(postID: 101, atBottom: false, token: model.historyViewportToken, account: model.accountGeneration, channelID: 23)
        let autoload = NativeHistoryAutoload(), content = CGRect(x: 0, y: 0, width: 800, height: 4000)
        func at(_ y: CGFloat) -> CGRect { CGRect(x: 0, y: y, width: 800, height: 500) }
        func settle(_ y: CGFloat) { autoload.settled(model: model, reader: model.historyViewportToken, content: content, visible: at(y), flipped: true) }
        autoload.moved(from: at(3500), to: at(3480), flipped: true); settle(3480)
        try await server.session.settle()
        XCTAssertEqual(server.pages.count, 1, "Leaving the end")
        autoload.moved(from: at(3000), to: at(3520), flipped: true); autoload.moved(from: at(3520), to: at(3500), flipped: true); settle(3500)
        settle(3500)
        try await server.session.wait("newer") { model.posts.last?.id == 160 && !model.loadingHistory }
        XCTAssertEqual(newer(server).count, 1); XCTAssertEqual(older(server).count, 0)
    }

    func testOpeningALinkedMessageNearTheTopDoesNotLoadUntilScrolled() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        try await read(server, opening: 60) { reader in
            let model = reader.model
            XCTAssertTrue(model.viewingMessageContext, reader.name)
            XCTAssertEqual(model.posts.map(\.id), Array(45...75), reader.name)
            XCTAssertEqual(self.older(server).count + self.newer(server).count, 0, reader.name + " loaded during the jump")
            let revision = model.historyScrollRevision
            try await reader.gesture(toTop: 90, released: false)
            try await server.session.wait("page") { self.older(server).count == 1 }
            let before = try self.reading(reader)
            reader.release()
            try await server.session.wait("added") { model.posts.first?.id == 15 && !model.loadingHistory }
            try await reader.settle()
            XCTAssertEqual(try XCTUnwrap(try reader.offset(before.id), reader.name), before.offset, accuracy: 4, reader.name)
            XCTAssertEqual(model.historyScrollRevision, revision, "Paging is not a jump")
            XCTAssertTrue(model.viewingMessageContext, reader.name)
        }
    }

    func testThreadsKeepTheirButtons() async throws {
        for native in [false, true] {
            let server = Server(count: 50, viewed: 50)
            server.rows[23]! += (51...150).map { server.row($0, text: "Reply \($0)", thread: 50) }
            let model = server.session.model()
            await server.session.connect(model)
            defer { model.signOutLocally() }
            try await server.session.wait("live") { model.liveStatus == .live }
            model.selection = 23; model.loadSelection(); await model.historyTask?.value
            await model.openThread(try XCTUnwrap(model.posts.last))
            XCTAssertTrue(model.canLoadOlderReplies)
            let thread = NativeThreadView(appearancePreferences: .init(defaults: nil), model: model)
            let host = NSHostingView(rootView: AnyView(native ? thread.usingNativeMessageViewport() : thread))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 680), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            let reader = Reader(name: native ? "native" : "standard", model: model, host: host, window: window)
            try await reader.settle()
            server.pages = []
            for _ in 0..<3 { try await reader.gesture(toTop: 200); try await reader.gesture(toTop: 0) }
            XCTAssertEqual(server.pages.count, 0, reader.name)
        }
    }

    func testACancelledOrReplacedConversationEndsAHeldPage() async throws {
        let server = Server(count: 200, viewed: 200, text: Self.text)
        server.rows[24] = (301...330).map { SessionTestServer.post($0, in: 24) }
        try await read(server) { reader in
            let model = reader.model
            try await reader.gesture(toTop: 40, released: false)
            try await server.session.wait("page") { self.older(server).count == 1 }
            model.selection = 24
            try await server.session.wait("other") { model.posts.first?.channel_id == 24 && !model.loadingHistory }
            reader.release()
            try await reader.settle(20)
            XCTAssertTrue(model.posts.allSatisfy { $0.channel_id == 24 }, reader.name)
            XCTAssertFalse(model.pagingHistory)
        }
    }
}

extension NativeUnreadOpeningTests.Reader {
    /// Moves the way a trackpad or a dragged scroll bar does, in a few steps between one start and one end.
    func gesture(toTop top: CGFloat? = nil, toBottom bottom: CGFloat? = nil, starts: Bool = true, released: Bool = true) async throws {
        let scroll = try scroll, count = model.posts.count
        if starts { NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll) }
        for step in 1...4 {
            // A page added below moves the end away, and nobody drags after it.
            if bottom != nil, model.posts.count != count { break }
            let visible = scroll.documentVisibleRect, end = scroll.documentView!.bounds.maxY - visible.height
            let target = max(0, min(end, top ?? end - (bottom ?? 0)))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: visible.minY + (target - visible.minY) * CGFloat(step) / 4))
            scroll.reflectScrolledClipView(scroll.contentView)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            try await settle(3)
        }
        if released { release() }
        try await settle(4)
    }
    func release() {
        if let scroll = try? scroll { NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll) }
    }
    /// One step of a wheel without gesture phases.
    func step(toTop top: CGFloat) async throws {
        let scroll = try scroll
        scroll.contentView.scroll(to: NSPoint(x: 0, y: top)); scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await settle(2)
    }
}
