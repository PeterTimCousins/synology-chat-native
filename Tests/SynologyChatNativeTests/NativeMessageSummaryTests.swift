import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeMessageSummaryTests: XCTestCase {
    /// Keeps a view on an invisible window and reads what VoiceOver would.
    private final class Mounted {
        let window: NSWindow
        let host: NSView
        init<V: View>(_ view: V, width: CGFloat = 520, height: CGFloat = 640) {
            let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
            self.host = host
        }
        func close() { window.orderOut(nil); window.contentView = nil; window.close() }
        func elements() -> [AnyObject] {
            host.layoutSubtreeIfNeeded()
            var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>(), found: [AnyObject] = []
            while let item = pending.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                found.append(item); pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return found
        }
        func strings() -> [String] {
            elements().flatMap { item -> [String] in
                let raw: Any? = item.accessibilityValue?()
                let value = raw as? String
                return [item.accessibilityLabel?(), item.accessibilityTitle?(), value].compactMap { $0 }.filter { !$0.isEmpty }
            }
        }
        func text() -> String { strings().joined(separator: "\n") }
        func button(_ label: String) -> AnyObject? {
            elements().first { $0.accessibilityRole?() == .button && ($0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label) }
        }
        /// SwiftUI only reports the contents of a scrolling list where they are pointed at.
        func buttonInList(_ label: String) -> AnyObject? {
            elementInList { hit in
                hit.accessibilityRole?() == .button && (hit.accessibilityLabel?() == label || hit.accessibilityTitle?() == label)
            }
        }
        func showsInList(_ text: String) -> Bool {
            elementInList { hit in
                let raw: Any? = hit.accessibilityValue?()
                return hit.accessibilityLabel?() == text || raw as? String == text
            } != nil
        }
        private func elementInList(_ matches: (AnyObject) -> Bool) -> AnyObject? {
            host.layoutSubtreeIfNeeded()
            for y in stride(from: CGFloat(4), to: host.bounds.height, by: 8) {
                for x in stride(from: CGFloat(8), to: host.bounds.width, by: 16) {
                    let point = window.convertPoint(toScreen: host.convert(NSPoint(x: x, y: y), to: nil))
                    if let hit = host.accessibilityHitTest(point) as AnyObject?, matches(hit) { return hit }
                }
            }
            return nil
        }
        func settle(_ rounds: Int = 15) async throws {
            for _ in 0..<rounds { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(15)) }
        }
    }

    private let server = SessionTestServer()
    private var mounted: [Mounted] = []
    override func tearDown() async throws {
        mounted.forEach { $0.close() }; mounted = []
        SessionTestProtocol.server = nil
    }
    private func mount<V: View>(_ view: V, width: CGFloat = 520, height: CGFloat = 640) async throws -> Mounted {
        let result = Mounted(view, width: width, height: height)
        mounted.append(result); try await result.settle(); return result
    }

    private func model(selecting channel: Int64 = 23, reactingAs extra: [[String: Any]] = []) async throws -> NativeChatPreviewModel {
        server.users += [["user_id": 11, "username": "maria", "nickname": "Maria", "type": "human", "human_type": "dsm"],
                         ["user_id": 12, "username": "build", "nickname": "Build bot", "type": "bot"]] + extra
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("the session") { model.canInteract && !model.channels.isEmpty }
        model.selection = channel
        await model.historyTask?.value
        return model
    }
    func testPhotoHasOnlyOneOpenAndSaveActionWithoutASecondFileCard() async throws {
        let model = try await model()
        let image = try post(["type": "file", "message": "", "file_props": ["name": "Photo.png", "size": 42000, "is_image": true, "image": ["width": 320, "height": 190]]])
        model.posts = [image]
        let row = try await mount(NativeMessageRow(post: image, model: model))
        let summary = try await mount(NativeMessageSummary(post: image, model: model))
        for view in [row, summary] {
            XCTAssertNotNil(view.button("Open image: Photo.png"), view.text())
            XCTAssertNotNil(view.button("Save Photo.png"), view.text())
            XCTAssertFalse(view.strings().contains("Photo.png"), view.text())
            XCTAssertNil(view.button("Save"), view.text())
        }
    }

    private func post(_ fields: [String: Any]) throws -> ChatPost {
        let base = SessionTestServer.post(100, in: 23)
        return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: base.merging(fields) { _, new in new }))
    }
    private func allowLinkPreviews(_ model: NativeChatPreviewModel) {
        model.handleLiveEvent(.init(name: "client.broadcast", payload: .object(["type": .string("setting.update"), "data": .object(["hide_post_url_preview": .bool(false)])])))
    }
    private func poll(expires: Double = 0, state: String = "open", anonymous: Bool = false, choices: Int = 2) -> [String: Any] {
        ["vote": ["state": state, "options": ["multiple": false, "anonymous": anonymous, "add_option": false, "expire_at": expires],
                  "choices": (1...choices).map { ["id": "c\($0)", "text": "Choice \($0)", "count": $0, "voters": [Int]()] as [String: Any] }] as [String: Any]]
    }
    private func card(_ text: String, styles: [String] = []) -> [String: Any] {
        ["text": text, "callback_id": "x", "actions": styles.map { ["type": "button", "name": $0, "value": $0, "text": $0.capitalized, "style": $0] }]
    }
    private func link(_ number: Int) -> [String: Any] {
        ["url": "https://example.com/\(number)", "title": "Page \(number)", "description": "About page \(number)"]
    }

    // MARK: Shared content

    func testSummaryShowsNamesEmojiCardsReactionsAndOneLinkPreview() async throws {
        let model = try await model()
        let rich = try post(["message": "@u:11 *ready* :smile:", "url_props": [link(1), link(2)],
                             "props": ["attachments": [card("Build *42* passed", styles: ["green", "red"])]],
                             "hashtags_additional": [["hashtag": "release", "user_id": 11]],
                             "reactions": [["sticker_name": "thumbsup", "user_ids": [10, 11]]]])
        XCTAssertTrue(model.linkPreviews(for: rich).isEmpty, "Previews stay hidden until the server allows them")
        allowLinkPreviews(model)
        var view = try await mount(NativeMessageSummary(post: rich, model: model))
        var text = view.text()
        XCTAssertFalse(text.contains("@u:11")); XCTAssertFalse(text.contains(":smile:")); XCTAssertFalse(text.contains("*ready*"))
        for expected in ["@maria", "Build 42 passed", "#release", "Page 1", "Maria"] { XCTAssertTrue(text.contains(expected), expected + " missing in " + text) }
        XCTAssertFalse(text.contains("Page 2"), "Only the first link preview belongs in a list")
        // Nothing in a summary can react, trigger an integration or change the message.
        XCTAssertNil(view.button("Hide link preview")); XCTAssertNil(view.button("Check message"))
        XCTAssertEqual(view.button("Green")?.isAccessibilityEnabled?(), false)

        let encrypted = try post(["channel_id": 24, "url_props": [link(1)], "props": ["encrypted": true]])
        XCTAssertTrue(model.linkPreviews(for: encrypted).isEmpty)
        view = try await mount(NativeMessageSummary(post: try post(["message": "", "props": ["attachments": [card("Only a card")]]]), model: model))
        text = view.text()
        XCTAssertTrue(text.contains("Only a card")); XCTAssertFalse(text.contains("Conversation event"))
    }

    func testSummaryShowsNothingFromAConversationThatIsNoLongerReadable() async throws {
        let model = try await model(selecting: 24)
        allowLinkPreviews(model)
        let result = try post(["message": "Private words", "props": ["attachments": [card("Private card")]], "url_props": [link(1)],
                               "reactions": [["sticker_name": "thumbsup", "user_ids": [11]]]])
        let view = try await mount(NativeMessageSummary(post: result, model: model))
        XCTAssertTrue(view.text().contains("Private words"))
        model.channels.removeAll { $0.id == 23 }
        try await view.settle()
        let text = view.text()
        XCTAssertTrue(text.contains("Message no longer available"))
        for hidden in ["Private words", "Private card", "Page 1", "Maria"] { XCTAssertFalse(text.contains(hidden), hidden) }
    }

    func testLockedEncryptedFileOffersNeitherItsNameNorItsActions() async throws {
        server.channels.append(SessionTestServer.channel(31, more: ["encrypted": true, "channel_key_enc": "locked"]))
        let model = try await model()
        let file = try post(["channel_id": 31, "type": "file", "message": "sealed", "file_props": ["name": "sealed-name", "size": 9, "is_image": false]])
        XCTAssertFalse(model.canRead(31))
        let view = try await mount(NativeMessageSummary(post: file, model: model, openDocument: {}))
        XCTAssertEqual(Set(view.strings().filter { !$0.isEmpty && $0 != "lock" && $0 != "Lock" }), ["Encrypted message"])
        XCTAssertTrue(model.threadCardActions(file).isEmpty)
    }

    func testLongContentStaysShortUntilExpanded() async throws {
        let model = try await model()
        let long = try post(["message": (1...30).map { "Line \($0)" }.joined(separator: "\n"),
                             "props": ["attachments": (1...12).map { card("Card \($0)\nwith a second line") }],
                             "reactions": (1...60).map { ["sticker_name": "sticker_\($0)", "user_ids": [11]] }])
        func height(_ expand: (() -> Void)?) async throws -> CGFloat {
            let host = NSHostingView(rootView: NativeMessageSummary(post: long, model: model, expandExcerpt: expand).frame(width: 480).fixedSize(horizontal: false, vertical: true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 600), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host
            defer { window.contentView = nil; window.close() }
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(15)) }
            return host.fittingSize.height
        }
        let short = try await height({}), full = try await height(nil)
        XCTAssertLessThan(short, 420); XCTAssertGreaterThan(full, 1000)
    }

    func testPollCanBeOpenedHereOnlyInItsOwnConversation() async throws {
        let model = try await model(selecting: 24)
        let vote = try post(["type": "vote", "message": "Lunch?", "props": poll(choices: 5)])
        var went = 0
        let view = try await mount(NativeMessageSummary(post: vote, model: model, showPollInConversation: { went += 1 }))
        let text = view.text()
        for expected in ["Lunch?", "Choice 1", "Choice 3", "2 more options", "15 votes"] { XCTAssertTrue(text.contains(expected), expected + " missing in " + text) }
        XCTAssertFalse(text.contains("Choice 4"))
        XCTAssertNil(view.button("Vote & results"))
        XCTAssertTrue(try XCTUnwrap(view.button("Open poll in conversation")).accessibilityPerformPress?() == true)
        XCTAssertEqual(went, 1)
        model.selection = 23; await model.historyTask?.value; try await view.settle()
        XCTAssertNotNil(view.button("Vote & results")); XCTAssertNil(view.button("Open poll in conversation"))
        // A vote made since the search arrives without searching again.
        let fresh = try post(["type": "vote", "message": "Lunch?", "props": poll(state: "delete")])
        model.collectionChanges.send(.init(accountGeneration: model.accountGeneration, channelID: 23, postID: 100, state: .updated(fresh)))
        try await view.settle()
        XCTAssertTrue(view.text().contains("This poll is no longer available.")); XCTAssertFalse(view.text().contains("Choice 1"))
    }

    func testDeletedPollSaysSoInAList() async throws {
        let model = try await model()
        let view = try await mount(NativeMessageSummary(post: try post(["type": "vote", "message": "Lunch?", "props": poll(expires: 5000, state: "delete")]), model: model))
        XCTAssertTrue(view.text().contains("This poll is no longer available.")); XCTAssertNil(view.button("Vote & results"))
        XCTAssertFalse(view.text().contains("Clos"))
    }

    func testPlainTextUsesNamesAndEmojiForCaptions() async throws {
        let model = try await model()
        let message = try post(["message": "> *Hi* @u:11\n```\n@u:11 :smile:\n```\n:smile:"])
        XCTAssertEqual(model.plainMessageText(message), "Hi @maria\n@u:11 :smile:\n\u{1F604}\u{FE0F}")
    }

    // MARK: Closing time

    func testPollClosingWordsChangeAtTheExactDeadline() throws {
        func decode(_ expires: Double, _ state: String = "open") throws -> ChatPoll {
            try XCTUnwrap(try post(["type": "vote", "props": self.poll(expires: expires, state: state)]).props?.vote)
        }
        let deadline = Date(timeIntervalSince1970: 2000)
        XCTAssertNil(ChatPollClosing(try decode(0), at: deadline))
        XCTAssertNil(ChatPollClosing(try decode(2_000_000, "delete"), at: deadline))
        let poll = try decode(2_000_000)
        XCTAssertEqual(ChatPollClosing(poll, at: deadline.addingTimeInterval(-0.001))?.state, .open)
        XCTAssertEqual(ChatPollClosing(poll, at: deadline)?.state, .closed)
        XCTAssertEqual(ChatPollClosing(poll, at: deadline.addingTimeInterval(60))?.label("noon"), "Closed noon")
        XCTAssertEqual(ChatPollClosing(try decode(2_000_000, "close"), at: deadline.addingTimeInterval(-60))?.label("noon"), "Closing date: noon")
    }

    func testPollInTheConversationShowsItsClosingTimeWithSecondsForVoiceOver() async throws {
        let model = try await model()
        let closes = Date().addingTimeInterval(86_400 * 3 + 17)
        let vote = try post(["type": "vote", "message": "Lunch?", "props": poll(expires: closes.timeIntervalSince1970 * 1000)])
        var view = try await mount(NativePollCard(post: vote, model: model))
        XCTAssertTrue(view.text().contains("Closes " + model.formattedDate(closes, includingSeconds: true)), view.text())
        let past = try post(["type": "vote", "message": "Lunch?", "props": poll(expires: 1_700_000_000_000)])
        view = try await mount(NativePollCard(post: past, model: model))
        XCTAssertTrue(view.text().contains("Closed "), view.text())
        view = try await mount(NativePollCard(post: try post(["type": "vote", "message": "Lunch?", "props": poll()]), model: model))
        XCTAssertFalse(view.text().contains("Clos"))
    }

    // MARK: Thread cards

    private func serveThread(_ root: [String: Any], reply: [String: Any]? = nil, in channel: Int = 24) {
        server.channels = server.channels.map { row in
            guard row["channel_id"] as? Int == channel else { return row }
            return row.merging(["subscribes": [root["post_id"]!]]) { _, new in new }
        }
        server.posts[channel] = [root] + (reply.map { [$0] } ?? [])
        server.answers["SYNO.Chat.Post.thread_list"] = { [server] fields in
            guard fields["channel_id"] == String(channel) else { return ["search_results": [Any](), "related_posts": [Any](), "total": 0] }
            return ["search_results": Array((server.posts[channel] ?? []).prefix(1)), "related_posts": reply.map { [$0] } ?? [], "total": 1]
        }
    }
    private func change(_ call: String, in channel: Int = 24, _ field: String, _ value: Any) {
        server.answers["SYNO.Chat.Post." + call] = { [server] _ in server.posts[channel]?[0][field] = value; return [:] }
    }

    func testSavingAndPinningAThreadSendsOneRequestAndShowsOnlyTheConfirmedState() async throws {
        serveThread(SessionTestServer.post(200, in: 24, replies: 1))
        change("star", "is_star", true); change("pin", "last_pin_at", 5000)
        let model = try await model()
        model.draft = "Unsent"
        let store = NativeThreadsStore()
        store.load(channelIDs: [24], using: model.threadCollection(channelID:offset:)); await store.task?.value
        let root = try XCTUnwrap(store.entries.first?.root)
        XCTAssertEqual(model.threadCardActions(root).map(\.title), ["Save message", "Pin message"])
        let changes = model.collectionChanges.sink { if case .updated(let post) = $0.state { store.update(post) } }
        defer { changes.cancel() }
        let saved = await model.applyThreadCardChange(.saved(true), to: root)
        XCTAssertTrue(saved)
        let pinned = await model.applyThreadCardChange(.pinned(true), to: try XCTUnwrap(store.entries.first?.root))
        XCTAssertTrue(pinned)
        XCTAssertEqual(server.calls.filter { ["SYNO.Chat.Post.star", "SYNO.Chat.Post.pin"].contains($0) }.count, 2)
        let current = try XCTUnwrap(store.entries.first?.root)
        XCTAssertEqual(model.threadCardActions(current).map(\.title), ["Remove from saved", "Unpin message"])
        XCTAssertEqual(store.entries.first?.replyCount, 1)
        // The state in an old menu no longer applies, so nothing is sent.
        let repeated = await model.applyThreadCardChange(.saved(true), to: current)
        XCTAssertTrue(repeated); XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Post.star" }.count, 1)
        XCTAssertEqual(model.selection, 23); XCTAssertEqual(model.draft, "Unsent"); XCTAssertNil(model.threadRoot)
    }

    func testPinningOrVotingOnAnOldMessageFromAListKeepsTheHistoryInBetweenReachable() async throws {
        let choices: [[String: Any]] = [["id": "a", "text": "Soup", "count": 1, "voters": [10]]]
        let props: [String: Any] = ["vote": ["state": "open", "options": ["multiple": false, "anonymous": false, "add_option": false, "expire_at": 0], "choices": choices] as [String: Any]]
        server.extraAPIs = ["SYNO.Chat.Post.Vote"]
        server.answers["SYNO.Chat.Post.Vote.get_choices"] = { _ in ["choices": choices] }
        server.answers["SYNO.Chat.Post.Vote.vote"] = { _ in [:] }
        server.answers["SYNO.Chat.Post.list"] = { [server] fields in
            guard fields["channel_id"] == "23", let all = server.posts[23] else { return nil }
            let count = Int(fields["prev_count"] ?? "") ?? 30
            guard let id = Int(fields["post_id"] ?? "") else { return ["posts": Array(all.suffix(count))] }
            guard let at = all.firstIndex(where: { $0["post_id"] as? Int == id }) else { return ["posts": [Any]()] }
            return ["posts": Array(all[max(0, at - count)...at])]
        }
        for votes in [false, true] {
            let old = SessionTestServer.post(200, in: 23, replies: 1).merging(votes ? ["type": "vote", "props": props] : [:]) { _, new in new }
            server.posts[23] = [old] + (201..<300).map { SessionTestServer.post($0, in: 23) }
            change("pin", in: 23, "last_pin_at", 5000)
            let model = try await model()
            model.loadSelection(); await model.historyTask?.value
            XCTAssertEqual(model.posts.first?.id, 270); XCTAssertTrue(model.canLoadOlder)
            var updated: ChatPost?
            let changes = model.collectionChanges.sink { if case .updated(let post) = $0.state { updated = post } }
            defer { changes.cancel() }
            let revision = model.pollRevision
            if votes {
                _ = try await model.updatePoll(try post(old), action: .vote(["a"]))
                XCTAssertGreaterThan(model.pollRevision, revision, "Other copies of the poll read it again")
            } else {
                let pinned = await model.applyThreadCardChange(.pinned(true), to: try post(old))
                XCTAssertTrue(pinned)
            }
            XCTAssertEqual(updated?.id, 200, "The list still receives the change")
            XCTAssertEqual(model.posts.map(\.id), Array(270..<300))
            await model.loadOlder()
            XCTAssertEqual(model.posts.map(\.id), Array(240..<300))
            while model.canLoadOlder, model.posts.count < 100 {
                let before = model.posts.count
                await model.loadOlder()
                guard model.posts.count > before else { break }
            }
            XCTAssertEqual(model.posts.map(\.id), Array(200..<300))
            model.signOutLocally()
        }
    }

    func testUnconfirmedPinKeepsTheOldStateAndOffersACheckInsteadOfARepeat() async throws {
        serveThread(SessionTestServer.post(200, in: 24, replies: 1))
        server.answers["SYNO.Chat.Post.pin"] = { _ in [:] }
        let model = try await model()
        let root = try post(["post_id": 200, "channel_id": 24])
        let confirmed = await model.applyThreadCardChange(.pinned(true), to: root)
        XCTAssertFalse(confirmed); XCTAssertNotNil(model.error)
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Post.pin" }.count, 1)
        XCTAssertEqual(model.threadCardActions(root).map(\.title), ["Save message", "Verify pin state"])
        let checked = await model.applyThreadCardChange(.verifyPin, to: root)
        XCTAssertTrue(checked)
        XCTAssertEqual(model.threadCardActions(root).map(\.title), ["Save message", "Pin message"])
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Post.pin" }.count, 1)
    }

    func testReadOnlyConversationKeepsSavingButNotPinning() async throws {
        server.channels.append(SessionTestServer.channel(40, type: "chatbot", more: ["creator_id": 12]))
        let model = try await model()
        let root = try post(["post_id": 300, "channel_id": 40])
        XCTAssertNotNil(model.readOnlyConversation(try XCTUnwrap(model.channels.first { $0.id == 40 })))
        XCTAssertEqual(model.threadCardActions(root).map(\.change), [.saved(true)])
        let refused = await model.applyThreadCardChange(.pinned(true), to: root)
        XCTAssertTrue(refused); XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.pin"))
    }

    func testUpdateDuringAReadAsksTheServerAgainSoTheOlderPageCannotUndoIt() async throws {
        let store = NativeThreadsStore(), old = try post(["post_id": 1]), new = try post(["post_id": 1, "is_star": true])
        var reads = 0, pending: CheckedContinuation<Void, Never>?
        let load: NativeThreadsStore.Loader = { _, _ in
            reads += 1
            if reads == 2 { await withCheckedContinuation { pending = $0 } }
            return ChatThreadCollectionPage(search_results: [reads == 3 ? new : old], related_posts: [], total: 1)
        }
        store.load(channelIDs: [23], using: load); await store.task?.value
        store.load(channelIDs: [23], using: load)
        while pending == nil { await Task.yield() }
        store.update(new)
        XCTAssertEqual(store.entries.first?.root.is_star, true)
        pending?.resume(); await store.task?.value
        XCTAssertEqual(reads, 3); XCTAssertEqual(store.entries.first?.root.is_star, true)
    }

    func testThreadCardOpensAPollFromAnotherConversationInItsThreadFirst() async throws {
        let vote = SessionTestServer.post(200, in: 24, replies: 1).merging(["type": "vote", "message": "Lunch?", "props": poll()]) { _, new in new }
        serveThread(vote, reply: SessionTestServer.post(201, in: 24, thread: 200))
        let model = try await model()
        let view = try await mount(NativeThreadsView(model: model), width: 740, height: 680)
        try await server.wait("the poll") { view.buttonInList("Open poll in conversation") != nil }
        XCTAssertNil(view.buttonInList("Vote & results")); XCTAssertEqual(model.selection, 23)
        _ = try XCTUnwrap(view.buttonInList("Open poll in conversation")).accessibilityPerformPress?()
        XCTAssertEqual(model.selection, 24)
        model.loadPendingLocationOnAppearance() // The main window reads a newly selected conversation.
        try await server.wait("the thread") { model.threadRoot?.id == 200 }
    }

    func testThreadPreviewClosesWhenItsMessageIsDeletedOrAccessIsLost() async throws {
        let file = SessionTestServer.post(200, in: 24, replies: 0).merging(["type": "file", "file_props": ["name": "Plan.txt", "size": 5, "is_image": false]]) { _, new in new }
        serveThread(file)
        let model = try await model()
        for deletes in [true, false] {
            let view = try await mount(NativeThreadsView(model: model), width: 740, height: 680)
            try await server.wait("the file") { view.buttonInList("Preview Plan.txt") != nil }
            XCTAssertNotNil(view.buttonInList("Save"))
            _ = try XCTUnwrap(view.buttonInList("Preview Plan.txt")).accessibilityPerformPress?()
            XCTAssertEqual(model.documentPreviewPost?.id, 200); XCTAssertNotNil(model.searchDocumentOwner)
            if !deletes {
                model.channels.removeAll { $0.id == 24 }
            } else {
                model.collectionChanges.send(.init(accountGeneration: model.accountGeneration, channelID: 24, postID: 200, state: .deleted))
            }
            XCTAssertNil(model.documentPreviewPost); XCTAssertNil(model.searchDocumentOwner)
            view.close(); mounted.removeLast()
        }
    }

    func testPreviewsOpenedFromThreadsAndRemindersNameTheirList() async throws {
        let file = SessionTestServer.post(200, in: 24, replies: 0).merging(["type": "file", "file_props": ["name": "Plan.txt", "size": 5, "is_image": false],
                                                                          "props": ["remind_at": 4_000_000_000_000]]) { _, new in new }
        server.extraAPIs = ["SYNO.Chat.Post.Reminder"]
        server.answers["SYNO.Chat.Post.Reminder.list"] = { _ in ["posts": [file]] }
        serveThread(file)
        let model = try await model(selecting: 24)
        for (list, label) in [(AnyView(NativeThreadsView(model: model)), "Thread"), (AnyView(NativeRemindersView(model: model)), "Reminder")] {
            let view = try await mount(list, width: 740, height: 680)
            try await server.wait("the file in " + label) { view.buttonInList("Preview Plan.txt") != nil }
            _ = try XCTUnwrap(view.buttonInList("Preview Plan.txt")).accessibilityPerformPress?()
            try await server.wait("the preview from " + label) { view.window.attachedSheet != nil }
            let sheet = try XCTUnwrap(view.window.attachedSheet)
            sheet.alphaValue = 0
            func labels(_ item: AnyObject, depth: Int = 0) -> [String] {
                let raw: Any? = item.accessibilityValue?()
                let own = [item.accessibilityLabel?(), raw as? String].compactMap { $0 }
                return depth > 30 ? own : own + (item.accessibilityChildren?() ?? []).flatMap { labels($0 as AnyObject, depth: depth + 1) }
            }
            let expected = label + " \u{00B7} Channel 24"
            for _ in 0..<40 where !labels(sheet).contains(expected) { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(labels(sheet).contains(expected), "\(labels(sheet))")
            model.closeDocumentPreview()
            try await server.wait("the preview to close") { view.window.attachedSheet == nil }
            view.close(); mounted.removeLast()
        }
    }

    func testClosingAPollOpenedFromAListKeepsTheConversationCovered() async throws {
        serveThread(SessionTestServer.post(200, in: 24, replies: 0))
        let model = try await model()
        let view = try await mount(NativeThreadsView(model: model), width: 740, height: 680)
        XCTAssertTrue(model.conversationLibraryVisible)
        model.conversationLibraryVisible = false // What NativePollView does as it closes.
        XCTAssertTrue(model.conversationLibraryVisible)
        view.close(); mounted.removeLast()
        try await server.wait("the list to go") { !model.conversationLibraryVisible }
    }

    // MARK: Dialogs

    func testForwardAndReminderDialogsShowTheMessageAsItLooks() async throws {
        server.extraAPIs = ["SYNO.Chat.Post.Reminder"]
        let mention = SessionTestServer.post(100, in: 23).merging(["message": "@u:11 *ready* :smile:", "props": ["remind_at": 1_700_000_000_000]]) { _, new in new }
        server.answers["SYNO.Chat.Post.Reminder.get"] = { _ in ["remind_at": 0] }
        server.answers["SYNO.Chat.Post.Reminder.list"] = { _ in ["posts": [mention]] }
        let model = try await model()
        let message = try post(["message": "@u:11 *ready* :smile:"])
        let views = [try await mount(NativeForwardMessageView(model: model, post: message), width: 620, height: 650),
                     try await mount(NativeReminderEditor(model: model, post: message), width: 530, height: 360),
                     try await mount(NativeRemindersView(model: model), width: 720, height: 600),
                     try await mount(NativeMessageReadStatusView(model: model, post: message, initialUnread: false), width: 500, height: 570)]
        for (index, view) in views.enumerated() {
            try await server.wait("dialog \(index)") { view.text().contains("@maria") }
            XCTAssertFalse(view.text().contains("@u:11"), "Dialog \(index)"); XCTAssertFalse(view.text().contains(":smile:"), "Dialog \(index)")
        }
        let file = try post(["type": "file", "message": "", "file_props": ["name": "Plan.txt", "size": 5, "is_image": false]])
        let forward = try await mount(NativeForwardMessageView(model: model, post: file), width: 620, height: 650)
        XCTAssertTrue(forward.showsInList("Plan.txt")); XCTAssertNil(forward.buttonInList("Save"))
        XCTAssertFalse(server.calls.contains { $0.hasSuffix(".forward") || $0.hasSuffix("Reminder.set") })
    }

    func testCappedMessageGrowsInPlaceUpToItsLimit() async throws {
        final class Log { var appeared = 0; var grow: (() -> Void)? }
        struct Growing: View {
            let log: Log
            @State private var height: CGFloat = 40
            var body: some View {
                Color.clear.frame(width: 100, height: height).onAppear { log.appeared += 1; log.grow = { height += 60 } }
            }
        }
        let log = Log()
        let view = try await mount(NativeCappedMessage(height: 150) { Growing(log: log) }.frame(width: 400), width: 400, height: 600)
        for expected in [40, 100, 150, 150] as [CGFloat] {
            XCTAssertEqual(view.host.fittingSize.height, expected, accuracy: 0.5)
            log.grow?(); try await view.settle()
        }
        XCTAssertEqual(log.appeared, 1, "Replacing the message while it grows would load its picture again")
        var pending = [view.host], scroll: NSScrollView?
        while let next = pending.popLast() { if let found = next as? NSScrollView { scroll = found }; pending += next.subviews }
        XCTAssertEqual(try XCTUnwrap(scroll).frame.height, 150, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(scroll?.documentView).frame.height, 280, accuracy: 0.5)
    }

    // MARK: Card buttons

    func testCardButtonColoursMapDocumentedNamesAndStayReadable() {
        XCTAssertEqual(["green", "grey", "gray", "red", "orange", "blue", "teal", "Primary", "danger", "default", "purple", ""].map(ChatBotActionStyle.init(serverValue:)),
                       [.green, .grey, .grey, .red, .orange, .blue, .teal, .primary, .danger, .grey, .grey, .grey])
        func luminance(_ c: ChatBotActionStyle.RGB) -> Double {
            func part(_ v: Double) -> Double { let s = v / 255; return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
            return 0.2126 * part(c.0) + 0.7152 * part(c.1) + 0.0722 * part(c.2)
        }
        // The card surfaces from NativeChatColors.
        for style in ChatBotActionStyle.allCases {
            for (color, surface) in [(style.rgb.light, (255.0, 255.0, 255.0)), (style.rgb.dark, (34.0, 37.0, 42.0))] {
                for tint in [ChatBotActionStyle.tint, ChatBotActionStyle.pressedTint] {
                    func mix(_ a: Double, _ b: Double) -> Double { a * tint + b * (1 - tint) }
                    let back = luminance((mix(color.0, surface.0), mix(color.1, surface.1), mix(color.2, surface.2))), front = luminance(color)
                    XCTAssertGreaterThanOrEqual((max(back, front) + 0.05) / (min(back, front) + 0.05), 4.5, "\(style) at \(tint)")
                }
            }
        }
    }

    // MARK: Layout

    func testReactionsSitAboveTheRepliesOfAMessage() async throws {
        let model = try await model()
        let message = try post(["message": "Ready", "comment_count": 2, "reactions": [["sticker_name": "thumbsup", "user_ids": [10, 11]]]])
        let view = try await mount(NativeMessageRow(post: message, model: model))
        func top(_ words: String) throws -> CGFloat {
            let item = try XCTUnwrap(view.elements().first {
                $0.accessibilityRole?() == .button && ($0.accessibilityLabel?() ?? "").localizedCaseInsensitiveContains(words)
            }, "\(words) in \(view.text())")
            return try XCTUnwrap(item.accessibilityFrame?()).maxY
        }
        XCTAssertGreaterThan(try top("thumbs"), try top("2 replies"), "Screen positions count upwards")
    }

    func testPollBarsCompareEachOptionWithTheMostPopular() throws {
        let poll = try XCTUnwrap(try post(["type": "vote", "props": poll(choices: 3)]).props?.vote)
        XCTAssertEqual(NativePollBar.maximum(of: poll), max(1, poll.choices.map(\.count).max() ?? 0))
        XCTAssertEqual(NativePollBar.share(0, of: 1), 0)
        XCTAssertEqual(NativePollBar.share(1, of: 4), 0.25)
        XCTAssertEqual(NativePollBar.share(4, of: 4), 1)
        XCTAssertEqual(NativePollBar.share(3, of: 0), 1, "A bar never leaves its track")
    }

    func testRenderMessageRows() async throws {
        let model = try await model()
        let first = try post(["message": "The *release* uses `swift build` now", "comment_count": 2,
                              "reactions": [["sticker_name": "thumbsup", "user_ids": [10, 11]]]])
        let vote = try post(["type": "vote", "message": "Lunch?", "props": poll(choices: 3)])
        for style in [ChatAppearanceStyle.light, .dark] {
            let image = try await renderEvidence(VStack(alignment: .leading, spacing: 8) {
                NativeMessageRow(post: first, model: model)
                NativeMessageRow(post: vote, model: model)
            }.padding(20).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
                .environment(\.nativeChatStyle, style).preferredColorScheme(style.colorScheme),
                name: "rows-" + (style == .dark ? "dark" : "light"), width: 640, height: 420)
            XCTAssertGreaterThan(image.pixelsWide, 0)
        }
    }

    func testRenderEvidence() async throws {
        server.extraAPIs = ["SYNO.Chat.Post.Reminder"]
        let closes = (Date().addingTimeInterval(86_400 * 3).timeIntervalSince1970 * 1000).rounded()
        let vote = SessionTestServer.post(200, in: 24, replies: 4).merging(["creator_id": 11, "type": "vote", "message": "Where should we meet, @u:10?", "props": poll(expires: closes, anonymous: true, choices: 5)]) { _, new in new }
        serveThread(vote, reply: SessionTestServer.post(201, in: 24, thread: 200).merging(["creator_id": 11, "message": "*Choice 3* please :smile:", "reactions": [["sticker_name": "thumbsup", "user_ids": [10, 11]]]]) { _, new in new })
        let model = try await model()
        allowLinkPreviews(model)
        server.answers["SYNO.Chat.Post.Reminder.get"] = { _ in ["remind_at": 0] }
        server.answers["SYNO.Chat.Post.Reminder.list"] = { fields in
            guard let channel = Int(fields["channel_id"] ?? ""), channel != 24 else { return ["posts": [Any]()] }
            return ["posts": [
                SessionTestServer.post(100 + channel, in: channel).merging(["message": "@u:11 *ready* :smile:", "props": ["remind_at": closes]]) { _, new in new },
                SessionTestServer.post(200 + channel, in: channel).merging(["type": "file", "message": "Notes for @u:11", "props": ["remind_at": closes],
                                                                         "file_props": ["name": "Plan.txt", "size": 5000, "is_image": false]]) { _, new in new }]]
        }
        let styles = ["green", "grey", "red", "orange", "blue", "teal", "primary", "danger", "unknown"]
        let rich = try post(["creator_id": 12, "message": "@u:11 the *release* is `ready` :smile:\n> quoted line\nThird line\nFourth line", "url_props": [link(1), link(2)],
                             "props": ["attachments": [card("Build *42* passed", styles: styles)]],
                             "hashtags_additional": [["hashtag": "release", "user_id": 11]],
                             "reactions": [["sticker_name": "thumbsup", "user_ids": [10, 11]]]])
        let image = try post(["type": "file", "message": "Floor plan for @u:11", "file_props": ["name": "Plan.png", "size": 42_000, "is_image": true, "image": ["width": 320, "height": 190]]])
        for style in [ChatAppearanceStyle.light, .dark] {
            func themed<V: View>(_ view: V) -> some View {
                view.foregroundColor(NativeChatColors.text).background(NativeChatColors.surface)
                    .environment(\.nativeChatStyle, style).preferredColorScheme(style.colorScheme)
            }
            let name = style == .dark ? "dark" : "light"
            _ = try await renderEvidence(themed(VStack(alignment: .leading, spacing: 24) {
                NativeMessageSummary(post: rich, model: model, expandExcerpt: {})
                HStack {
                    ForEach(ChatBotActionStyle.allCases, id: \.self) { kind in
                        Button { } label: { Text(verbatim: kind.rawValue.capitalized).fixedSize() }.buttonStyle(NativeBotActionButtonStyle(style: kind))
                    }
                }
                NativeMessageSummary(post: image, model: model, openDocument: {}, expandExcerpt: {})
            }.padding(20).frame(width: 640, height: 900, alignment: .topLeading)), name: "summary-" + name, width: 640, height: 900)
            _ = try await renderEvidence(themed(NativeForwardMessageView(model: model, post: image)), name: "forward-" + name, width: 620, height: 650)
            _ = try await renderEvidence(themed(NativePollCard(post: try post(["type": "vote", "message": "Lunch?", "props": poll(expires: closes, anonymous: true)]), model: model)
                .padding(20)), name: "poll-card-" + name, width: 560, height: 260)
            _ = try await renderEvidence(themed(NativeReminderEditor(model: model, post: rich)), name: "reminder-editor-" + name, width: 530, height: 480)
            _ = try await renderEvidence(themed(NativeRemindersView(model: model)), name: "reminders-" + name, width: 720, height: 600)
            let threads = try await renderEvidence(themed(NativeThreadsView(model: model)), name: "threads-" + name, width: 740, height: 680)
            XCTAssertGreaterThan(threads.pixelsWide, 0)
        }
    }
}
