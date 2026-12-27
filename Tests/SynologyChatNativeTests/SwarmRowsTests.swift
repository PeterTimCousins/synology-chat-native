#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// The message list, and what is opened from one of its rows. Synthetic server and hidden windows only.
@MainActor final class SwarmRowsTests: XCTestCase {
    /// Stands in for a sheet, so that nothing appears on screen.
    private final class SheetWindow: NSWindow {
        var opened: NSWindow?
        override var attachedSheet: NSWindow? { opened }
        func open() { opened = NSWindow() }
        func close(_: Void) { opened = nil; NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: self) }
    }
    @MainActor private final class Reports { var bottoms: [Bool] = [] }
    @MainActor private struct Harness {
        let server: SessionTestServer
        let model: NativeChatPreviewModel
        let coordinator: NativeVirtualTimeline.Coordinator
        let scroll: NativeTableTimeline.Scroll
        let document: NativeVirtualTimeline.Document
        let window: SheetWindow
        let reports: Reports
        let inThread: Bool
        func update(latest: UUID? = nil) {
            coordinator.update(NativeVirtualTimeline(model: model, onBottomChanged: { reports.bottoms.append($0) }, inThread: inThread, threadLatestRequest: latest))
        }
        func settle() async {
            for _ in 0..<14 {
                window.contentView?.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            }
        }
        func cell(_ row: NativeTableTimelineState.Row) -> NativeVirtualTimeline.Cell? {
            document.subviews.lazy.compactMap { $0 as? NativeVirtualTimeline.Cell }.first { $0.identity == row }
        }
        func host(_ row: NativeTableTimelineState.Row) -> NSView? { cell(row)?.host }
        var distanceFromEnd: CGFloat { document.bounds.maxY - scroll.documentVisibleRect.maxY }
        func move(to y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
            scroll.input?()
        }
    }
    private func decode<T: Decodable>(_ value: [String: Any]) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }
    private func post(_ id: Int, thread: Int = 0, channel: Int = 23) throws -> ChatPost {
        try decode(SessionTestServer.post(id, in: channel, thread: thread))
    }
    private func harness(inThread: Bool = false) async throws -> Harness {
        _ = NSApplication.shared
        let server = SessionTestServer()
        server.extraAPIs = ["SYNO.Chat.Post.Vote"]
        server.posts[23] = (100..<160).map { SessionTestServer.post($0, in: 23) }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        XCTAssertTrue(model.connected, model.error ?? "")
        model.selection = 23
        try await server.wait("the history") { model.liveStatus == .live && !model.loadingHistory }
        model.posts = try (100..<160).map { try post($0) }
        if inThread {
            model.threadRoot = try post(150)
            model.replies = try (200..<260).map { try post($0, thread: 150) }
        }
        let reports = Reports()
        let view = NativeVirtualTimeline(model: model, onBottomChanged: { reports.bottoms.append($0) }, inThread: inThread), coordinator = view.makeCoordinator()
        let scroll = view.makeTimelineView(coordinator: coordinator)
        let document = try XCTUnwrap(scroll.documentView as? NativeVirtualTimeline.Document)
        let window = SheetWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 360), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        addTeardownBlock { @MainActor in window.opened = nil; coordinator.detach(); window.contentView = nil; window.close() }
        let result = Harness(server: server, model: model, coordinator: coordinator, scroll: scroll, document: document, window: window, reports: reports, inThread: inThread)
        result.update(); await result.settle()
        XCTAssertEqual(result.distanceFromEnd, 0, accuracy: 1)
        return result
    }

    // MARK: Sheets opened from a row

    func testARowKeepsItsSheetWhileNewMessagesPushItAway() async throws {
        for inThread in [false, true] {
            let value = try await harness(inThread: inThread)
            let row: NativeTableTimelineState.Row = .post(inThread ? 259 : 159), host = try XCTUnwrap(value.host(row))
            value.window.open()
            for start in stride(from: 300, to: 360, by: 10) {
                let added = try (start..<(start + 10)).map { try post($0, thread: inThread ? 150 : 0) }
                if inThread { value.model.replies += added } else { value.model.posts += added }
                value.update(); await value.settle()
                XCTAssertEqual(value.distanceFromEnd, 0, accuracy: 1, "The list goes on following new messages")
            }
            XCTAssertTrue(value.host(row) === host, "The row that owns the sheet must not be loaded again")
            XCTAssertEqual(value.document.debugDiagnostics["host_order_is_canonical"] as? Bool, true)
            value.window.close(())
            await value.settle()
            XCTAssertNil(value.cell(row), "Closing the sheet releases the row")
        }
    }

    func testASheetSurvivesALoadOfTheSameConversationButNotAnotherConversation() async throws {
        let value = try await harness(), row = NativeTableTimelineState.Row.post(159), host = try XCTUnwrap(value.host(row))
        value.window.open()
        value.server.posts[23] = (400..<430).map { SessionTestServer.post($0, in: 23) }
        let token = value.model.historyViewportToken
        value.model.handleLiveEvent(.init(name: "client.post.delete_batch", payload: .object(["channel_id_list": .array([.integer(23)])])))
        value.update(); await value.settle()
        try await value.server.wait("the new page") { !value.model.loadingHistory && value.model.posts.last?.id == 429 }
        value.update(); await value.settle()
        XCTAssertNotEqual(value.model.historyViewportToken, token)
        XCTAssertTrue(value.host(row) === host)
        XCTAssertFalse(try XCTUnwrap(value.cell(row)).frame.intersects(value.document.bounds), "A row that left the page is not drawn over it")
        XCTAssertEqual(value.distanceFromEnd, 0, accuracy: 1)
        value.model.selection = 24
        value.update(); await value.settle()
        XCTAssertNil(value.cell(row))
        XCTAssertNil(host.superview)
    }

    func testADeletedMessageClosesItsSheetUnlessThereIsWorkInIt() async throws {
        for working in [false, true] {
            let value = try await harness(), row = NativeTableTimelineState.Row.post(158), host = try XCTUnwrap(value.host(row)), owner = UUID()
            value.window.open()
            value.model.setUnfinishedWork(working ? .form : nil, owner: owner)
            value.model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(23), "post_id": .integer(158)])))
            value.update(); await value.settle()
            XCTAssertFalse(value.model.posts.contains { $0.id == 158 })
            XCTAssertEqual(value.host(row) === host, working)
            value.model.endUnfinishedWork(owner: owner)
            value.window.close(()); await value.settle()
            XCTAssertNil(value.cell(row))
        }
    }

    // MARK: Position and read reports

    func testEveryNewMessageAtTheEndIsReportedOnce() async throws {
        for inThread in [false, true] {
            let value = try await harness(inThread: inThread)
            value.update(); await value.settle()
            let before = value.reports.bottoms.count
            for id in [300, 301] {
                let added = try post(id, thread: inThread ? 150 : 0)
                if inThread { value.model.replies.append(added) } else { value.model.posts.append(added) }
                value.update(); await value.settle()
            }
            XCTAssertEqual(value.reports.bottoms.count, before + 2)
            value.update(); await value.settle()
            XCTAssertEqual(value.reports.bottoms.count, before + 2)
            // Away from the end nothing new counts as read.
            value.move(to: 0); await value.settle()
            XCTAssertEqual(value.reports.bottoms.last, false)
            let away = value.reports.bottoms.count
            let unseen = try post(302, thread: inThread ? 150 : 0)
            if inThread { value.model.replies.append(unseen) } else { value.model.posts.append(unseen) }
            value.update(); await value.settle()
            XCTAssertEqual(value.reports.bottoms.count, away)
        }
    }

    func testSmallStepsUpFromTheEndAddUp() async throws {
        for inThread in [false, true] {
            let value = try await harness(inThread: inThread)
            for step in 1...5 {
                value.move(to: value.scroll.documentVisibleRect.minY - 10)
                await value.settle(); value.update(); await value.settle()
                XCTAssertEqual(value.distanceFromEnd, CGFloat(step * 10), accuracy: 1.5)
            }
        }
    }

    func testANewMessageIsStillFollowedAfterOneSmallStep() async throws {
        let value = try await harness()
        value.move(to: value.scroll.documentVisibleRect.minY - 10); await value.settle()
        value.model.posts.append(try post(300)); value.update(); await value.settle()
        XCTAssertEqual(value.distanceFromEnd, 0, accuracy: 1)
    }

    func testScrollingAKeptPageIsNotUndoneWhenItsRefreshEnds() async throws {
        let value = try await harness()
        value.model.loadingHistory = true
        // Another visit shows the kept page at once, while it is still being refreshed.
        value.model.selection = nil; value.model.selection = 23
        value.model.loadingHistory = true
        value.model.posts = try (100..<160).map { try post($0) }
        value.update(); await value.settle()
        value.move(to: 400); await value.settle()
        let place = value.scroll.documentVisibleRect.minY
        XCTAssertGreaterThan(value.distanceFromEnd, 100)
        value.model.loadingHistory = false
        value.update(); await value.settle()
        XCTAssertEqual(value.scroll.documentVisibleRect.minY, place, accuracy: 60)
        XCTAssertGreaterThan(value.distanceFromEnd, 100)
        value.model.showLatestMessages(); value.update(); await value.settle()
        XCTAssertEqual(value.distanceFromEnd, 0, accuracy: 1)
    }

    func testAReplySentDuringALoadIsShownWhenTheLoadEnds() async throws {
        let value = try await harness(inThread: true)
        value.move(to: 0); await value.settle()
        value.model.loadingThread = true; value.update(); await value.settle()
        let request = UUID()
        value.model.replies.append(try post(300, thread: 150))
        value.update(latest: request); await value.settle()
        XCTAssertGreaterThan(value.distanceFromEnd, 100)
        value.model.loadingThread = false
        value.update(latest: request); await value.settle()
        XCTAssertEqual(value.distanceFromEnd, 0, accuracy: 1)
    }

    func testAnUnchangedPageIsNotDescribedAgainForEachCharacter() async throws {
        let value = try await harness()
        value.model.posts = try (100..<1100).map { try post($0) }
        value.update(); await value.settle()
        func cost(_ work: () -> Void) -> Double {
            let start = CFAbsoluteTimeGetCurrent()
            for _ in 0..<5 { work(); value.update() }
            return CFAbsoluteTimeGetCurrent() - start
        }
        let changed = cost { value.model.posts[0] = value.model.posts[0] }
        let typed = cost { value.model.draft += "a" }
        XCTAssertLessThan(typed, changed / 2)
    }

    // MARK: An edit out of view

    func testAnEditScrolledOutOfViewOffersTheWayBack() async throws {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil), owner = UUID()
        model.channels = [try decode(["channel_id": 23, "name": "Synthetic", "type": "channel", "encrypted": false, "unread": 0])]
        model.selection = 23; model.posts = try (100..<160).map { try post($0) }
        model.scrollPostID = 120
        let root = NSHostingView(rootView: AnyView(NativeVirtualTimeline(model: model, onBottomChanged: { _ in }, fixtureEditors: [120: .init(owner: owner, text: "Unsaved text")])))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 680, height: 520), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        addTeardownBlock { @MainActor in root.rootView = AnyView(EmptyView()); window.contentView = nil; window.close() }
        func settle() async throws {
            for _ in 0..<14 { root.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        }
        func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) } }
        try await settle()
        model.scrollPostID = nil; try await settle()
        model.beginMessageEditing(owner: owner); try await settle()
        let scroll = try XCTUnwrap(views(NativeTableTimeline.Scroll.self, in: root).first)
        let editor = try XCTUnwrap(views(NSTextView.self, in: root).first { $0.isEditable && !$0.isFieldEditor })
        XCTAssertFalse(model.editorIsOutOfView(inThread: false))
        scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView); try await settle()
        XCTAssertTrue(model.editorIsOutOfView(inThread: false))
        XCTAssertFalse(model.editorIsOutOfView(inThread: true))
        XCTAssertTrue(window.makeFirstResponder(scroll))
        model.parkedEditScrollRequest = UUID(); try await settle()
        XCTAssertFalse(model.editorIsOutOfView(inThread: false))
        XCTAssertNil(model.parkedEditScrollRequest)
        XCTAssertTrue(editor.convert(editor.bounds, to: scroll.contentView).intersects(scroll.documentVisibleRect))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "Unsaved text")
        model.endMessageEditing(owner: owner); try await settle()
        XCTAssertFalse(model.editorIsOutOfView(inThread: false))
    }

    // MARK: Polls

    func testAVoteNeverReplacesOneMadeOnAnotherDevice() async throws {
        let value = try await harness(), server = value.server, model = value.model
        var mine: Set<String> = [], sent: [[String]] = []
        func choices() -> [[String: Any]] {
            ["a", "b"].map { ["id": $0, "text": "Option " + $0, "count": mine.contains($0) ? 1 : 0, "voters": mine.contains($0) ? [10] : []] }
        }
        func poll() -> [String: Any] {
            var row = SessionTestServer.post(500, in: 23)
            row["type"] = "vote"
            row["props"] = ["vote": ["choices": choices(), "cronjob_id": 0, "state": "open",
                                     "options": ["add_option": false, "anonymous": false, "expire_at": 0, "multiple": true]]]
            return row
        }
        server.answers["SYNO.Chat.Post.list"] = { $0["post_id"] == "500" ? ["posts": [poll()]] : nil }
        server.answers["SYNO.Chat.Post.Vote.get_choices"] = { _ in ["choices": choices()] }
        server.answers["SYNO.Chat.Post.Vote.vote"] = { fields in
            let ids = (try? JSONSerialization.jsonObject(with: Data((fields["choice_ids"] ?? "").utf8))) as? [String] ?? []
            sent.append(ids); mine = Set(ids); return [:]
        }
        let target: ChatPost = try decode(poll())
        model.posts.append(target)
        try await server.wait("live") { model.canInteract }
        let store = NativePollStore()
        defer { store.clear() }
        store.refresh(model: model, post: target)
        try await server.wait("the poll") { !store.busy }
        XCTAssertNotNil(store.details, store.failure ?? "")
        mine = ["a"] // The phone votes while this Mac is offline.
        store.update(model: model, post: target, action: .vote(["b"]))
        try await server.wait("the refusal") { !store.busy }
        XCTAssertEqual(store.failure, "Your vote changed on another device. Check your choice and vote again.")
        XCTAssertEqual(sent, [])
        XCTAssertEqual(store.details?.poll.selected(by: 10), ["a"], "The window now shows the other vote")
        store.update(model: model, post: target, action: .vote(["a", "b"]))
        try await server.wait("the vote") { !store.busy }
        XCTAssertNil(store.failure)
        XCTAssertEqual(sent, [["a", "b"]])
    }

    // MARK: Snippets

    func testARefreshedThreadHeaderKeepsAPastedSnippetOfTheMainConversation() async throws {
        let value = try await harness(inThread: true), model = value.model
        model.reviewPastedText("Pasted into the main conversation", inThread: false)
        let paste = try XCTUnwrap(model.pastedSnippet)
        model.threadRoot = try post(150)
        XCTAssertEqual(model.pastedSnippet?.id, paste.id)
        model.threadRoot = try post(151)
        XCTAssertNil(model.pastedSnippet)
    }

    func testAFilenameThatCannotBeUsedSaysWhy() throws {
        for name in ["src/main.swift", "", String(repeating: "x", count: 256)] {
            XCTAssertEqual(NativeSnippetDraft.filenameProblem(name)?.localizedDescription, "Enter a filename of up to 255 bytes without folders or control characters.")
        }
        XCTAssertEqual(NativeSnippetDraft.filenameProblem("a\"b.txt")?.localizedDescription, "Leave double quotes out of the filename.")
        XCTAssertNil(NativeSnippetDraft.filenameProblem(" notes.txt "))
        XCTAssertThrowsError(try NativeSnippetDraft(filename: "a\"b.txt", content: "x").validated())
    }

    // MARK: Text

    func testNeighbouringLinesShareOneSelectionAndKeepTheirOwnFormatting() {
        let blocks = ChatMessageFormatting.blocks("One *line\nTwo* lines\n\nFour\n* Item\nAfter\n```code```")
        let passages = ChatMessageFormatting.passages(blocks)
        XCTAssertEqual(passages.map(\.block.kind), [.paragraph, .bullet, .paragraph, .code])
        XCTAssertEqual(passages[0].following, ["Two* lines", "", "Four"])
        XCTAssertEqual(passages.flatMap { [$0.block.text] + $0.following }, blocks.map(\.text))
    }

    func testJoinedLinesKeepTheHeightOfSeparateLines() {
        func height(_ view: some View) -> CGFloat {
            let host = NSHostingView(rootView: view.lineSpacing(3).frame(width: 400, alignment: .leading)); return host.fittingSize.height
        }
        for text in ["One\nTwo\nThree", "One\n\nThree", "One\n \nThree\n\n\nSix"] {
            let blocks = ChatMessageFormatting.blocks(text)
            let separate = height(VStack(alignment: .leading, spacing: 3) { ForEach(Array(blocks.enumerated()), id: \.offset) { NativeFormattedMessageBlock(block: $0.element) } })
            let joined = height(VStack(alignment: .leading, spacing: 3) { ForEach(Array(ChatMessageFormatting.passages(blocks).enumerated()), id: \.offset) { NativeFormattedMessageBlock(block: $0.element.block, following: $0.element.following) } })
            XCTAssertEqual(joined, separate, accuracy: 5, text.debugDescription)
        }
    }

    func testALinkFollowedByThousandsOfBracketsStaysFast() {
        let text = "https://a.example/(x)" + String(repeating: ")", count: 20_000), start = CFAbsoluteTimeGetCurrent()
        let value = ChatMessageFormatting.inline(text)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 2)
        XCTAssertEqual(value.runs.compactMap(\.link).map(\.absoluteString), ["https://a.example/(x)"])
    }

    func testACommandReplyIsCopiedWholeWithNames() async throws {
        let value = try await harness(), pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        value.model.copyCommandReply("First\nSecond\n@u:10", to: pasteboard)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(copied.hasPrefix("First\nSecond\n"))
        XCTAssertFalse(copied.contains("@u:10"))
        XCTAssertTrue(copied.contains("synthetic"))
    }

    // MARK: After a reconnect

    func testAReconnectKeepsLinkCardsAndAsksAgainForMissingPictures() async throws {
        let value = try await harness(), model = value.model
        try await value.server.settle()
        let pictures = model.linkPictureGeneration, avatars = model.avatars.retries, stickers = model.stickers.retries, hidden = model.hidesLinkPreviews
        var changes = 0
        let watch = model.$hidesLinkPreviews.dropFirst().sink { _ in changes += 1 }
        defer { watch.cancel() }
        model.resyncAfterConnection()
        XCTAssertEqual(changes, 0, "Hiding the cards for a moment would close a playing video")
        XCTAssertEqual(model.hidesLinkPreviews, hidden)
        XCTAssertGreaterThan(model.linkPictureGeneration, pictures)
        XCTAssertEqual(model.avatars.retries, avatars + 1)
        XCTAssertEqual(model.stickers.retries, stickers + 1)
    }
}
#endif
