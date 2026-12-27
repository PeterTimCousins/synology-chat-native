import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeSearchMemoryTests: XCTestCase {
    private func post(_ id: Int, saved: Bool = false) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject:
            ["post_id": id, "channel_id": 24, "creator_id": 10, "type": "normal", "message": "Result \(id)",
             "create_at": id, "is_star": saved]))
    }
    private func state(_ rows: [ChatPost], query: String = "proposal") -> NativeSearchMemory.State {
        var state = NativeSearchMemory.State()
        state.query = query; state.searched = true; state.allConversations = true
        state.pages = .init(rows: rows)
        return state
    }

    func testAClosingWindowCannotPutAClearedSearchBack() throws {
        let memory = NativeSearchMemory(), opened = memory.revision
        memory.remember(state([try post(1)]), revision: opened)
        XCTAssertEqual(memory.state?.query, "proposal")
        memory.clear()
        memory.remember(state([try post(1)]), revision: opened)
        XCTAssertNil(memory.state)
    }

    func testLockingEncryptionAndSigningOutForgetTheSearch() async throws {
        let server = SessionTestServer(), model = server.model()
        await server.connect(model)
        model.searchMemory.remember(state([]), revision: model.searchMemory.revision)
        model.lockEncryption()
        XCTAssertNil(model.searchMemory.state)
        model.searchMemory.remember(state([]), revision: model.searchMemory.revision)
        model.signOutLocally()
        XCTAssertNil(model.searchMemory.state)
    }

    func testScrollPositionIsTheFirstReadableRow() {
        let position = NativeSearchScrollPosition()
        position.update([7: -40, 8: 10, 9: 120, 10: 260])
        XCTAssertEqual(position.topResult, 9)
        position.update([:])
        XCTAssertEqual(position.topResult, 9)
    }

    func testReopeningSearchShowsTheSameResultsAtTheSamePlace() async throws {
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession()
        defer { session.cleanup() }
        let model = session.model
        var saved = state(try (1...60).map { try post($0) })
        saved.topResult = 40
        model.searchMemory.remember(saved, revision: model.searchMemory.revision)
        model.selection = 23
        let restored = try await show(model) { host in
            XCTAssertTrue(self.texts(host).contains("proposal"), "The query returns")
        }
        XCTAssertEqual(restored.pages.rows.count, 60)
        XCTAssertEqual(restored.query, "proposal")
        XCTAssertTrue(restored.allConversations)
        XCTAssertFalse(restored.needsSearch)
        XCTAssertEqual(try XCTUnwrap(restored.topResult), 40, accuracy: 2)

        // Losing a conversation removes its rows from the remembered search.
        model.channels.removeAll { $0.id == 24 }
        let filtered = try await show(model) { _ in }
        XCTAssertTrue(filtered.pages.rows.isEmpty)
    }

    func testABulkDeletionSearchesAgainWhileSearchIsOpen() async throws {
        let server = SessionTestServer(), model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        // Going live reads results again, because changes may have been missed.
        try await server.wait("live") { model.liveStatus == .live }
        var saved = state([try post(1), try post(2)])
        saved.activeQuery = .init(keyword: "proposal", filters: .init())
        saved.submittedGlobalChannels = model.readableSearchChannelIDs
        model.searchMemory.remember(saved, revision: model.searchMemory.revision)
        server.searchResults = [SessionTestServer.post(2, in: 24)]
        let left = try await show(model) { _ in
            XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.search"))
            model.handleLiveEvent(.init(name: "client.post.delete_batch", payload: .object(["channel_id_list": .array([.integer(24)])])))
            try await server.wait("search") { server.calls.contains("SYNO.Chat.Post.search") }
            try await server.settle()
        }
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Post.search" }.count, 1)
        XCTAssertEqual(left.pages.rows.map(\.id), [2], "The deleted message must not return")
        XCTAssertFalse(left.needsSearch)
    }

    func testSearchFromAnEncryptedConversationLooksEverywhereElse() async throws {
        let server = SessionTestServer()
        server.channels.append(SessionTestServer.channel(30, more: ["encrypted": true]))
        server.searchResults = [SessionTestServer.post(2, in: 24)]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        model.selection = 30
        var limited = NativeSearchMemory.State(); limited.query = "Message"
        limited.activeQuery = .init(keyword: "Message", filters: .init()); limited.activeChannelID = 30
        limited.searched = true; limited.needsSearch = true
        model.searchMemory.remember(limited, revision: model.searchMemory.revision)
        let left = try await show(model) { host in
            XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.search"), "A scope that cannot be searched must not be repeated")
            func field(_ view: NSView) -> NSSearchField? { (view as? NSSearchField) ?? view.subviews.lazy.compactMap(field).first }
            let input = try XCTUnwrap(field(host)); XCTAssertEqual(input.stringValue, "Message")
            XCTAssertTrue(try XCTUnwrap(host.window).makeFirstResponder(input))
            let editor = try XCTUnwrap(input.currentEditor() as? NSTextView)
            _ = try XCTUnwrap(input.delegate as? NativeSearchTextField.Coordinator).control(input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            try await server.wait("search") { server.calls.contains("SYNO.Chat.Post.search") }
            try await server.settle()
        }
        XCTAssertEqual(left.pages.rows.map(\.id), [2]); XCTAssertNil(left.activeChannelID)
        XCTAssertFalse(left.allConversations, "The choice for ordinary conversations is not changed")

        model.selection = 24
        let searches = server.calls.filter { $0 == "SYNO.Chat.Post.search" }.count
        let elsewhere = try await show(model) { _ in }
        XCTAssertTrue(elsewhere.allConversations, "The switch agrees with results that came from every conversation")
        XCTAssertEqual(elsewhere.pages.rows.map(\.id), [2]); XCTAssertNil(elsewhere.activeChannelID)
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Post.search" }.count, searches)
        model.selection = 30
        model.searchMemory.clear()
        _ = try await renderEvidence(NativeMessageSearchView(model: model), name: "search-encrypted", width: 680, height: 640)
    }

    func testLockingWhileSearchIsOpenClearsIt() async throws {
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession()
        defer { session.cleanup() }
        let model = session.model
        model.searchMemory.remember(state([try post(1)]), revision: model.searchMemory.revision)
        _ = try await show(model) { _ in }
        XCTAssertNotNil(model.searchMemory.state)
        model.lockEncryption()
        XCTAssertNil(model.searchMemory.state)
    }

    private func texts(_ view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
    }
    /// Opens search offscreen, closes it, and returns what it left behind.
    private func show(_ model: NativeChatPreviewModel, check: (NSView) async throws -> Void) async throws -> NativeSearchMemory.State {
        struct Container: View {
            @ObservedObject var model: NativeChatPreviewModel
            @ObservedObject var visible: Visible
            var body: some View { if visible.value { NativeMessageSearchView(model: model) } else { Color.clear } }
        }
        let visible = Visible()
        let host = NSHostingView(rootView: Container(model: model, visible: visible))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func pause() async throws {
            for _ in 0..<25 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
        }
        try await pause()
        try await check(host)
        visible.value = false
        try await pause()
        return try XCTUnwrap(model.searchMemory.state)
    }
    private final class Visible: ObservableObject { @Published var value = true }
}
