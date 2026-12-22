import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatBookmarkTests: XCTestCase {
    private func post(_ id:Int = 1, channel:Int = 93, starred:Bool = false, starAt:Int = 0, thread:Int = 0) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:[
            "post_id":id,"channel_id":channel,"creator_id":10,"message":"Synthetic saved message","type":"normal",
            "create_at":1000,"is_star":starred,"star_at":starAt,"thread_id":thread]))
    }
    private func api() async throws -> ChatAPIClient {
        let configuration = URLSessionConfiguration.ephemeral;configuration.protocolClasses = [BookmarkStub.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://synthetic.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:configuration))
        try await api.discover();return api
    }
    private func model() async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(client:try await api(),restoreNotificationPreference:false)
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0}"#.utf8))]
        model.selection = 93;model.connected = true;model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    override func tearDown() { BookmarkStub.handler = nil;BookmarkStub.held = nil;BookmarkStub.holdWrites = false;super.tearDown() }
    func testAPIUsesPersonalStarUnstarV5AndRejectsInvalidIDs() async throws {
        var methods:[String] = []
        BookmarkStub.handler = { fields in
            XCTAssertEqual(fields["version"],"5");XCTAssertEqual(fields["post_id"],"123")
            XCTAssertNil(fields["channel_id"]);XCTAssertNil(fields["is_star"])
            methods.append(fields["method"]!);return Data(#"{"success":true}"#.utf8)
        }
        let api = try await api()
        try await api.setBookmark(postID:123,enabled:true);try await api.setBookmark(postID:123,enabled:false)
        do { try await api.setBookmark(postID:0,enabled:true);XCTFail("Invalid ID sent") } catch ChatAPIError.invalidResponse { }
        XCTAssertEqual(methods,["star","unstar"])
    }
    func testModelPublishesReadbackInMainAndThreadWithoutChangingMessage() async throws {
        var enabled = false
        BookmarkStub.handler = { fields in
            switch fields["method"] {
            case "star":enabled = true
            case "unstar":enabled = false
            case "list":
                let id = Int(fields["post_id"]!)!
                return try JSONSerialization.data(withJSONObject:["success":true,"data":["posts":[[
                    "post_id":id,"channel_id":93,"creator_id":10,"message":"Synthetic saved message","type":"normal",
                    "create_at":1000,"is_star":enabled,"star_at":enabled ? 2000 : 0,"thread_id":id == 2 ? 1 : 0]]]])
            default:XCTFail("Unexpected method")
            }
            return Data(#"{"success":true}"#.utf8)
        }
        let model = try await model();let root = try post();let reply = try post(2,thread:1)
        model.posts = [root];model.threadRoot = root;model.replies = [reply]
        let saved = await model.setBookmark(root,enabled:true);XCTAssertTrue(saved)
        XCTAssertEqual(model.posts.first?.is_star,true);XCTAssertEqual(model.threadRoot?.is_star,true)
        let savedReply = await model.setBookmark(reply,enabled:true);XCTAssertTrue(savedReply)
        XCTAssertEqual(model.replies.first?.is_star,true);XCTAssertEqual(model.replies.first?.thread_id,1)
        let removed = await model.setBookmark(model.posts[0],enabled:false);XCTAssertTrue(removed)
        XCTAssertEqual(model.posts.first?.is_star,false);XCTAssertEqual(model.posts.first?.message,root.message)
        XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }
    func testSavingOlderSearchResultsPreservesTheLoadedConversationAndReplyWindows() async throws {
        let model = try await model()
        let root = try post(30), loadedReply = try post(34, thread: 30)
        model.posts = [root]; model.threadRoot = root; model.replies = [loadedReply]
        model.draft = "Conversation draft"; model.replyDraft = "Reply draft"
        var savedIDs: [Int64] = []
        let observer = model.collectionChanges.sink { change in
            if case .updated(let canonical) = change.state, canonical.is_star == true { savedIDs.append(canonical.id) }
        }
        defer { observer.cancel() }
        BookmarkStub.handler = { fields in
            if fields["method"] == "star" { return Data(#"{"success":true}"#.utf8) }
            XCTAssertEqual(fields["method"], "list")
            let id = try XCTUnwrap(fields["post_id"].flatMap(Int.init))
            return try JSONSerialization.data(withJSONObject: ["success": true, "data": ["posts": [[
                "post_id": id, "channel_id": 93, "thread_id": id == 31 ? 30 : 0, "creator_id": 10,
                "type": "normal", "message": "Earlier match", "create_at": 1000, "is_star": true
            ]]]])
        }
        for target in [try post(2), try post(31, thread: 30)] {
            let saved = await model.setBookmark(target, enabled: true)
            XCTAssertTrue(saved)
        }
        XCTAssertEqual(savedIDs, [2, 31])
        XCTAssertEqual(model.posts.map(\.id), [30])
        XCTAssertEqual(model.replies.map(\.id), [34])
        XCTAssertEqual(model.threadRoot?.id, 30)
        model.posts = [try post(50)]
        let savedRoot = await model.setBookmark(root, enabled: true)
        XCTAssertTrue(savedRoot)
        XCTAssertEqual(model.threadRoot?.is_star, true)
        XCTAssertEqual(model.posts.map(\.id), [50])
        XCTAssertEqual(model.replies.map(\.id), [34])
        XCTAssertEqual(model.draft, "Conversation draft")
        XCTAssertEqual(model.replyDraft, "Reply draft")
    }

    func testFailureAndMismatchedReadbackDoNotOptimisticallyChangeBookmark() async throws {
        for failWrite in [true,false] {
            BookmarkStub.handler = { fields in
                if fields["method"] == "star" { return Data((failWrite ? #"{"success":false,"error":{"code":500}}"# : #"{"success":true}"#).utf8) }
                return Data(#"{"success":true,"data":{"posts":[{"post_id":1,"channel_id":93,"creator_id":10,"message":"Synthetic saved message","type":"normal","create_at":1000,"is_star":false}]}}"#.utf8)
            }
            let model = try await model();let target = try post();model.posts = [target]
            let result = await model.setBookmark(target,enabled:true)
            XCTAssertFalse(result);XCTAssertEqual(model.posts.first?.is_star,false)
            XCTAssertNotNil(model.error);XCTAssertTrue(model.pendingMessageActions.isEmpty)
        }
    }
    func testLostAcknowledgementUsesExactBookmarkStateWithoutRepeatingTheWrite() async throws {
        let model = try await model(), root = try post(), reply = try post(2, thread: 1)
        model.posts = [root]; model.threadRoot = root; model.replies = [reply]
        model.draft = "Conversation draft"; model.replyDraft = "Reply draft"
        var saved: Set<Int> = []
        var calls: [String] = []
        BookmarkStub.handler = { fields in
            let id = try XCTUnwrap(fields["post_id"].flatMap(Int.init))
            let method = try XCTUnwrap(fields["method"])
            calls.append(method)
            switch method {
            case "star": saved.insert(id)
            case "unstar": saved.remove(id)
            case "list":
                XCTAssertEqual(fields["thread_id"], id == 2 ? "1" : nil)
                return try JSONSerialization.data(withJSONObject: ["success": true, "data": ["posts": [[
                    "post_id": id, "channel_id": 93, "creator_id": 10, "message": "Synthetic saved message",
                    "type": "normal", "create_at": 1000, "is_star": saved.contains(id), "thread_id": id == 2 ? 1 : 0
                ]]]])
            default: XCTFail("Unexpected bookmark operation")
            }
            throw URLError(.networkConnectionLost)
        }
        for target in [root, reply] {
            for enabled in [true, false] {
                calls.removeAll()
                let confirmed = await model.setBookmark(target, enabled: enabled)
                XCTAssertTrue(confirmed)
                XCTAssertEqual(calls, [enabled ? "star" : "unstar", "list"])
                XCTAssertEqual((target.isReply ? model.replies : model.posts).first?.is_star, enabled)
                XCTAssertNil(model.error)
            }
        }
        XCTAssertEqual(model.draft, "Conversation draft")
        XCTAssertEqual(model.replyDraft, "Reply draft")
        XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }

    func testLostBookmarkReplyWithUnchangedStateDoesNotPublishSuccess() async throws {
        let model = try await model(), target = try post()
        model.posts = [target]
        var calls: [String] = []
        BookmarkStub.handler = { fields in
            calls.append(try XCTUnwrap(fields["method"]))
            if fields["method"] == "star" { throw URLError(.networkConnectionLost) }
            return Data(#"{"success":true,"data":{"posts":[{"post_id":1,"channel_id":93,"creator_id":10,"message":"Original","type":"normal","create_at":1000,"is_star":false}]}}"#.utf8)
        }
        let confirmed = await model.setBookmark(target, enabled: true)
        XCTAssertFalse(confirmed)
        XCTAssertEqual(calls, ["star", "list"])
        XCTAssertEqual(model.posts.first?.is_star, false)
        XCTAssertNotNil(model.error)
    }
    func testSignOutWhileWriteIsInFlightCannotPublishOrReadUsingOldAccount() async throws {
        let started = expectation(description:"Write held")
        BookmarkStub.holdWrites = true
        BookmarkStub.handler = { fields in
            XCTAssertEqual(fields["method"],"star");started.fulfill();return Data(#"{"success":true}"#.utf8)
        }
        let model = try await model();let target = try post();model.posts = [target]
        let task = Task { await model.setBookmark(target,enabled:true) }
        await fulfillment(of:[started],timeout:2)
        model.signOutLocally();BookmarkStub.held?.finish(Data(#"{"success":true}"#.utf8))
        let result = await task.value
        XCTAssertFalse(result);XCTAssertTrue(model.posts.isEmpty);XCTAssertNil(model.error)
    }
    func testBookmarkRejectsAReplyReturnedAsRootOrUnderAnotherParent() async throws {
        let model = try await model()
        let root = try post(), reply = try post(2, thread: 1)
        model.posts = [root]; model.threadRoot = root; model.replies = [reply]
        var updates = 0
        let subscription = model.collectionChanges.sink { _ in updates += 1 }
        defer { subscription.cancel() }
        for parent in [0, 3] {
            BookmarkStub.handler = { fields in
                if fields["method"] == "star" { return Data(#"{"success":true}"#.utf8) }
                XCTAssertEqual(fields["thread_id"], "1")
                return try JSONSerialization.data(withJSONObject: ["success": true, "data": ["posts": [[
                    "post_id": 2, "channel_id": 93, "creator_id": 10, "type": "normal", "message": "Wrong location",
                    "create_at": 1000, "is_star": true, "thread_id": parent]]]])
            }
            let saved = await model.setBookmark(reply, enabled: true)
            XCTAssertFalse(saved)
            XCTAssertEqual(model.posts.map(\.id), [1])
            XCTAssertEqual(model.replies.first?.is_star, false)
        }
        XCTAssertEqual(updates, 0)
    }

    func testParentDeletedDuringBookmarkWriteRetiresReplyWithoutReadbackOrRetry() async throws {
        let model = try await model()
        let root = try post(), reply = try post(2, thread: 1)
        model.posts = [root]; model.threadRoot = root; model.replies = [reply]
        let started = expectation(description: "Bookmark dispatched")
        var calls: [String] = []
        BookmarkStub.holdWrites = true
        BookmarkStub.handler = { fields in
            calls.append(fields["method"]!)
            if calls.count == 1 { started.fulfill() }
            return Data(#"{"success":true,"data":{"posts":[{"post_id":2,"channel_id":93,"creator_id":10,"type":"normal","message":"Removed reply","create_at":1000,"is_star":true,"thread_id":1}]}}"#.utf8)
        }
        let save = Task { await model.setBookmark(reply, enabled: true) }
        await fulfillment(of: [started], timeout: 2)
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(93), "post_id": .integer(1)])))
        BookmarkStub.held?.finish(Data(#"{"success":true}"#.utf8))
        let confirmed = await save.value
        XCTAssertFalse(confirmed)
        XCTAssertFalse(model.canAct(on: reply))
        XCTAssertEqual(model.error, "Message no longer available")
        BookmarkStub.holdWrites = false
        let retry = await model.setBookmark(reply, enabled: true)
        XCTAssertFalse(retry)
        XCTAssertEqual(calls, ["star"])
    }

    private func button(_ title: String, in host: NSView, window: NSWindow) -> AnyObject? {
        // The lazy result rows expose these buttons through AppKit hit testing
        // even when the inactive window has not populated its AX child list.
        for offset in stride(from: 5, through: Int(host.bounds.height), by: 10) {
            let y = host.isFlipped ? offset : Int(host.bounds.height) - offset
            for x in stride(from: 5, through: Int(host.bounds.width), by: 12) {
                let point = host.convert(NSPoint(x: x, y: y), to: nil)
                guard let item = host.accessibilityHitTest(window.convertPoint(toScreen: point)) as AnyObject?,
                      item.accessibilityRole?() == .button else { continue }
                if [item.accessibilityTitle?(), item.accessibilityLabel?()].contains(title) { return item }
            }
        }
        return nil
    }

    func testSaveAndRemoveFromSearchUpdatesTheSameWindowAndRefetchesFilteredResults() async throws {
        let model = try await model()
        model.posts = [try post(50)]
        model.draft = "Unsent search draft"
        var saved = false, failNext = true, calls: [String] = [], offsets: [String] = []
        BookmarkStub.handler = { fields in
            let method = try XCTUnwrap(fields["method"])
            calls.append(method)
            func reply(_ id: Int, saved: Bool) -> [String: Any] {
                ["post_id": id, "channel_id": 93, "thread_id": 9, "creator_id": 10, "type": "normal",
                 "message": "Proposal match", "create_at": 1000, "is_star": saved]
            }
            let payload: [String: Any]
            switch method {
            case "search":
                offsets.append(try XCTUnwrap(fields["offset"]))
                XCTAssertEqual(fields["in"], "[93]")
                XCTAssertEqual(fields["keyword"], #""proposal""#)
                let filtered = fields["has"] == #"["star"]"#
                let rows = filtered && !saved ? [] : [reply(11, saved: filtered && saved)]
                payload = ["search_results": rows, "total": filtered ? rows.count : 2]
            case "star", "unstar":
                XCTAssertEqual(fields["post_id"], "11")
                if failNext {
                    failNext = false
                    return Data(#"{"success":false,"error":{"code":105}}"#.utf8)
                }
                saved = method == "star"
                payload = [:]
            case "list":
                XCTAssertEqual(fields["thread_id"], "9")
                XCTAssertEqual(fields["post_id"], "11")
                payload = ["posts": [reply(11, saved: saved)]]
            default: throw ChatAPIError.unsupportedAPI
            }
            return try JSONSerialization.data(withJSONObject: ["success": true, "data": payload])
        }
        let host = NSHostingView(rootView: NativeMessageSearchView(model: model, fixedChannelID: 93)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func field(in view: NSView) -> NSSearchField? {
            (view as? NSSearchField) ?? view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        func button(_ title: String) -> AnyObject? {
            self.button(title, in: host, window: window)
        }
        func waitFor(_ check: () -> Bool, line: UInt = #line) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if check() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Search did not reach its expected state after \(calls)", line: line)
            throw ChatAPIError.invalidResponse
        }
        func submit(_ query: String) async throws {
            try await waitFor { field(in: host) != nil }
            let input = try XCTUnwrap(field(in: host))
            XCTAssertTrue(window.makeFirstResponder(input))
            let editor = try XCTUnwrap(input.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(query, replacementRange: editor.selectedRange())
            XCTAssertEqual(input.delegate?.control?(input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        }
        func press(_ title: String, line: UInt = #line) async throws {
            try await waitFor({ button(title)?.isAccessibilityEnabled?() == true }, line: line)
            XCTAssertEqual(button(title)?.accessibilityPerformPress?(), true)
        }
        try await submit("proposal")
        try await press("Save message")
        try await waitFor { model.error != nil && !model.pendingMessageActions.contains(11) }
        XCTAssertNil(button("Remove from saved"))
        try await press("Save message")
        try await waitFor { button("Remove from saved") != nil }
        try await press("More results")
        try await waitFor { offsets == ["0", "1"] && button("More results") == nil }
        XCTAssertNotNil(button("Remove from saved"), "An overlapping page must not undo confirmed bookmark state")
        try await submit("proposal has:bookmark ")
        try await press("Remove from saved")
        try await waitFor { offsets == ["0", "1", "0", "0"] && button("Open message") == nil }
        XCTAssertEqual(calls, ["search", "star", "star", "list", "search", "search", "unstar", "list", "search"])
        XCTAssertEqual(model.posts.map(\.id), [50])
        XCTAssertEqual(model.selection, 93)
        XCTAssertEqual(model.draft, "Unsent search draft")
    }

    func testBookmarkFromPinnedCardReadsBackTheSourceAndPreservesPinAndDrafts() async throws {
        let model = try await model()
        var saved = false
        var searches = 0
        var writes: [String] = []
        var reads: [String] = []
        func row(_ id: Int, saved: Bool) -> [String: Any] {
            ["post_id": id, "channel_id": 93, "thread_id": 0, "creator_id": 20,
             "message": "Pinned message \(id)", "type": "normal", "create_at": 1000,
             "last_pin_at": id == 42 ? 3000 : 2000, "is_sticky": id == 42,
             "is_star": saved, "star_at": saved ? 4000 : 0]
        }
        model.posts = try [42, 43].map {
            try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row($0, saved: $0 == 43)))
        }
        let neighbor = model.posts[1]
        model.draft = "Main draft"
        model.threadDrafts[42] = "Reply draft"
        BookmarkStub.handler = { fields in
            let method = try XCTUnwrap(fields["method"])
            let payload: [String: Any]
            switch method {
            case "search":
                searches += 1
                XCTAssertEqual(fields["in"], "[93]")
                XCTAssertEqual(fields["has"], #"["pin"]"#)
                // Simulate a search index that still contains the old bookmark flag.
                payload = ["search_results": [row(42, saved: false), row(43, saved: true)], "total": 2]
            case "star", "unstar":
                writes.append(method)
                XCTAssertEqual(fields["post_id"], "42")
                // First save is acknowledged but fails canonical confirmation.
                saved = writes.count > 1 && method == "star"
                payload = [:]
            case "list":
                reads.append(try XCTUnwrap(fields["post_id"]))
                XCTAssertEqual(fields["channel_id"], "93")
                XCTAssertEqual(fields["prev_count"], "0")
                XCTAssertEqual(fields["next_count"], "0")
                payload = ["posts": [row(42, saved: saved)]]
            default:
                XCTFail("Unexpected pinned-card method \(method)")
                throw ChatAPIError.unsupportedAPI
            }
            return try JSONSerialization.data(withJSONObject: ["success": true, "data": payload])
        }
        let host = NSHostingView(rootView: NativeMessageCollection(model: model, channelID: 93)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func waitFor(_ check: () -> Bool) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if check() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out waiting for pinned card")
            throw ChatAPIError.invalidResponse
        }
        func press(_ title: String) async throws {
            try await waitFor { self.button(title, in: host, window: window)?.isAccessibilityEnabled?() == true }
            let control = try XCTUnwrap(button(title, in: host, window: window))
            XCTAssertEqual(control.accessibilityPerformPress?(), true)
        }
        try await press("Save message")
        try await waitFor { model.error != nil && model.pendingMessageActions.isEmpty }
        XCTAssertEqual(model.posts.first?.is_star, false)
        try await press("Save message")
        try await waitFor { searches >= 2 && model.posts.first?.is_star == true && model.pendingMessageActions.isEmpty }
        try await press("Remove from saved")
        try await waitFor { model.posts.first?.is_star == false && model.pendingMessageActions.isEmpty }
        XCTAssertEqual(writes, ["star", "star", "unstar"])
        XCTAssertEqual(reads, ["42", "42", "42"])
        XCTAssertEqual(model.posts.map(\.id), [42, 43])
        XCTAssertEqual(model.posts.last?.is_star, neighbor.is_star)
        XCTAssertEqual(model.posts.last?.last_pin_at, neighbor.last_pin_at)
        XCTAssertEqual(model.posts.first?.last_pin_at, 3000)
        XCTAssertEqual(model.posts.first?.is_sticky, true)
        XCTAssertEqual(model.selection, 93)
        XCTAssertEqual(model.draft, "Main draft")
        XCTAssertEqual(model.threadDrafts[42], "Reply draft")
        XCTAssertNil(model.threadRoot)
    }

    func testSavedEncryptedFileOffersSaveOnlyWhileTheChannelIsUnlocked() async throws {
        struct Fixture: Decodable {
            let password, publicKey, wrappedPrivateKey, wrappedChannelKey, encryptedFilename: String
        }
        let source = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: source))
        let keys = ChatEncryptionSession()
        try keys.unlock(.init(public_key: fixture.publicKey, private_key_enc: fixture.wrappedPrivateKey), password: fixture.password)
        let model = NativeChatPreviewModel(client: try await api(), restoreNotificationPreference: false, encryption: keys)
        let channel: [String: Any] = ["channel_id": 23, "name": "Private", "type": "private", "encrypted": true,
                                      "unread": 0, "channel_key_enc": fixture.wrappedChannelKey]
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: channel))]
        model.connected = true
        let row: [String: Any] = ["post_id": 42, "channel_id": 23, "creator_id": 20, "type": "file", "message": "",
                                  "create_at": 1000, "is_star": true, "file_props": ["name": fixture.encryptedFilename]]
        BookmarkStub.handler = { fields in
            XCTAssertEqual(fields["method"], "search")
            XCTAssertEqual(fields["has"], #"["star"]"#)
            return try JSONSerialization.data(withJSONObject: ["success": true, "data": ["search_results": [row], "total": 1]])
        }
        let host = NSHostingView(rootView: NativeMessageCollection(model: model).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func showsSave() -> Bool {
            host.layoutSubtreeIfNeeded()
            return button("Save…", in: host, window: window)?.isAccessibilityEnabled?() == true
        }
        XCTAssertTrue(model.canRead(23))
        XCTAssertFalse(model.canSearchConversation(23))
        for _ in 0..<50 where !showsSave() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(showsSave())
        model.lockEncryption(reload: false)
        for _ in 0..<50 where showsSave() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(showsSave())
        XCTAssertTrue(model.downloadHistory.isEmpty)
    }

    func testSavedCollectionSpansConversationsFiltersUnstarredAndSortsBySaveTime() async throws {
        let store = NativeConversationLibraryStore()
        let values = [try post(1,starred:true,starAt:3000),try post(2,channel:94,starred:true,starAt:4000),try post(3,starred:true,starAt:4000),try post(4)]
        store.load(kind:.bookmarks,query:"",channelID:nil) { _,_,filters in
            XCTAssertEqual(filters.attribute,.star)
            return ChatSearchPage(search_results:values,total:4)
        }
        await store.task?.value
        XCTAssertEqual(store.posts.map(\.id),[3,2,1]);XCTAssertFalse(store.hasMore)
    }
}

private final class BookmarkStub: URLProtocol {
    static var handler: (([String:String]) throws -> Data)?
    static var holdWrites = false
    static var held: BookmarkStub?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.path.contains("SYNO.API.Info") {
            finish(Data(#"{"success":true,"data":{"SYNO.Chat.Post":{"path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"}}}"#.utf8));return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:2048)
            while stream.hasBytesAvailable { let count = stream.read(&buffer,maxLength:buffer.count);if count <= 0 { break };data.append(contentsOf:buffer.prefix(count)) }
        }
        var parts = URLComponents();parts.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        let fields = Dictionary((parts.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last })
        do {
            if Self.holdWrites && fields["method"] == "star" { Self.held = self;_ = try Self.handler?(fields);return }
            finish(try Self.handler?(fields) ?? Data(#"{"success":true}"#.utf8))
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    func finish(_ data:Data) {
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
