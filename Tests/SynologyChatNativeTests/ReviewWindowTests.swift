import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Keyboard focus, search, suggestions, links and dates: faults found when the fixes were reviewed.
@MainActor final class ReviewWindowTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
    private var server = SessionTestServer()

    private func model(_ configure: (SessionTestServer) -> Void = { _ in }) async throws -> NativeChatPreviewModel {
        server = SessionTestServer()
        server.users = [SessionTestServer.me,
                        ["user_id": 11, "username": "ann", "nickname": "Ann", "type": "human", "human_type": "dsm"]]
        server.channels = [SessionTestServer.channel(23, more: ["name": "design-review"]), SessionTestServer.channel(24, more: ["name": "release-planning"])]
        server.members = [23: [10, 11], 24: [10, 11]]
        server.posts[23] = [SessionTestServer.post(4, in: 23), SessionTestServer.post(1, in: 23, replies: 1)]
        server.posts[24] = [SessionTestServer.post(7, in: 24, replies: 1)]
        for method in ["enter", "leave", "view"] { server.answers["SYNO.Chat.Channel." + method] = { _ in [:] } }
        server.extraAPIs = ["SYNO.Chat.Admin.Setting"]
        server.answers["SYNO.Chat.Admin.Setting.get"] = { _ in ["allow_edit_message": true, "allow_edit_message_time_within_min": 0, "file_size_limit": 0, "hide_post_url_preview": false] }
        server.answers["SYNO.Chat.Post.delete"] = { _ in [:] }
        server.answers["SYNO.Chat.Post.list"] = { fields in
            switch fields["thread_id"] {
            case "1": return ["posts": [SessionTestServer.post(3, in: 23, thread: 1), SessionTestServer.post(1, in: 23, replies: 1)]]
            case "7": return ["posts": [SessionTestServer.post(8, in: 24, thread: 7), SessionTestServer.post(7, in: 24, replies: 1)]]
            default: return nil
            }
        }
        configure(server)
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func editor(_ label: String, in window: NSWindow) -> NativeComposerText.ComposerTextView? {
        views(NativeComposerText.ComposerTextView.self, in: window.contentView).first { $0.accessibilityLabel()?.hasPrefix(label) == true }
    }
    private func settle(_ window: NSWindow, _ rounds: Int = 14) async throws {
        for _ in 0..<rounds { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
    }
    private func show(_ view: some View, width: CGFloat = 1120, height: CGFloat = 730) async throws -> NSWindow {
        let window = KeyWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        window.contentView = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true)); window.orderBack(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil; window.close() }
        try await settle(window)
        return window
    }
    private func mount(_ model: NativeChatPreviewModel) async throws -> NSWindow {
        try await show(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)).usingNativeMessageViewport())
    }
    private func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }
    /// What is drawn at any point of the window, by its spoken text.
    private func element(_ label: String, in window: NSWindow) -> AnyObject? {
        guard let host = window.contentView else { return nil }
        for y in stride(from: 5, to: Int(host.bounds.height), by: 8) {
            for x in stride(from: 5, to: Int(host.bounds.width), by: 10) {
                let point = window.convertPoint(toScreen: host.convert(NSPoint(x: x, y: y), to: nil))
                guard let hit = host.accessibilityHitTest(point) as AnyObject? else { continue }
                // SwiftUI can answer with styled text, also where a plain string is declared.
                let words = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { name -> String? in
                    guard hit.responds(to: Selector(name)) else { return nil }
                    let value = hit.value(forKey: name)
                    return (value as? NSAttributedString)?.string ?? value as? String
                }
                if words.contains(label) { return hit }
            }
        }
        return nil
    }
    private func searchField(in window: NSWindow) async throws -> NativeSidebarSearchField.Field {
        let field = try XCTUnwrap(views(NativeSidebarSearchField.Field.self, in: window.contentView).first)
        XCTAssertTrue(window.makeFirstResponder(field)); try await settle(window)
        return field
    }

    // MARK: Who has the keyboard

    func testTheConversationRestoredAtSignInTakesTheKeyboard() async throws {
        _ = try await model()
        for viewFirst in [true, false] {
            let next = server.model()
            addTeardownBlock { @MainActor in next.signOutLocally() }
            var window: NSWindow?
            if viewFirst { window = try await mount(next) }
            await server.connect(next)
            try await server.wait("live") { next.liveStatus == .live }
            if window == nil { window = try await mount(next) }
            let shown = try XCTUnwrap(window)
            next.selection = 23; try await settle(shown)
            XCTAssertTrue(shown.firstResponder === editor("Message to", in: shown), "view first: \(viewFirst)")
        }
    }

    func testChoosingTheConversationTheAppMovedToGivesItTheKeyboard() async throws {
        let model = try await model(), window = try await mount(model)
        let field = try await searchField(in: window)
        model.movedByApp = true
        try XCTUnwrap(field.currentEditor() as? NSTextView).insertText("design", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(window)
        XCTAssertTrue(model.movedByApp, "Typing a search chooses nothing")
        try press("\r", 36, in: window); try await settle(window)
        XCTAssertEqual(model.selection, 23); XCTAssertEqual(field.stringValue, ""); XCTAssertFalse(model.movedByApp)
        XCTAssertTrue(window.firstResponder === editor("Message to", in: window))

        XCTAssertTrue(window.makeFirstResponder(field)); try await settle(window)
        model.movedByApp = true
        try press("\u{1b}", 53, in: window); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor("Message to", in: window), "Escape goes back to the message on purpose")

        XCTAssertTrue(window.makeFirstResponder(nil)); try await settle(window)
        model.movedByApp = true
        XCTAssertTrue(model.navigateToMessage(channelID: 23, postID: 4)); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor("Message to", in: window), "A message of the open conversation was opened")
    }

    func testAClickOnTheOpenConversationIsRecognised() async throws {
        let model = try await model(), window = try await mount(model)
        func tables(_ view: NSView?) -> [NSTableView] { views(NSTableView.self, in: view).filter { $0.selectedRow >= 0 } }
        try await server.wait("sidebar") { !tables(window.contentView).isEmpty }
        let table = try XCTUnwrap(tables(window.contentView).first), scroller = NativeSidebarScroller()
        let scroll = try XCTUnwrap(table.enclosingScrollView), probe = NSView(frame: scroll.convert(scroll.bounds, to: window.contentView))
        window.contentView?.addSubview(probe); scroller.update([], probe: probe); try await settle(window)
        XCTAssertTrue(scroller.table === table)
        func place(_ row: Int) -> NSPoint { let rect = table.rect(ofRow: row); return table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil) }
        XCTAssertTrue(scroller.isOpenRow(at: place(table.selectedRow), in: window))
        XCTAssertFalse(scroller.isOpenRow(at: place(0), in: window), "A heading")
        XCTAssertFalse(scroller.isOpenRow(at: place(table.selectedRow + 1), in: window), "Another conversation")
        XCTAssertFalse(scroller.isOpenRow(at: place(table.selectedRow), in: nil))
    }

    func testTheMessageBoxKeepsItsKeyboardBesideTheFilesPanel() async throws {
        let model = try await model(), window = try await mount(model)
        XCTAssertEqual(try XCTUnwrap(element("Files and links", in: window)).accessibilityPerformPress?(), true); try await settle(window)
        XCTAssertFalse(views(NSView.self, in: window.contentView).isEmpty)
        let main = try XCTUnwrap(editor("Message to", in: window))
        XCTAssertTrue(window.makeFirstResponder(main)); try await settle(window)
        model.draft = "Hello"; try await settle(window)
        let hint = NativeReturnKeyHint.text(.send, returnSends: NativeDesktopPreferences.returnSendsByDefault)
        XCTAssertNotNil(element(hint, in: window))
        // The same as closing a sheet: the window decides again who has the keyboard.
        model.selectConversation(23); try await settle(window)
        XCTAssertTrue(window.firstResponder === main)
        XCTAssertNotNil(element(hint, in: window), "The cursor is still in the message box")
    }

    func testOpeningTheOpenThreadFromAListGivesItsReplyBoxTheKeyboard() async throws {
        let model = try await model(), window = try await mount(model), root = try XCTUnwrap(model.posts.first { $0.id == 1 })
        await model.openThread(root); try await settle(window)
        let main = try XCTUnwrap(editor("Message to", in: window))
        for open in [{ model.navigateToThread(root, replyID: nil) }, { model.navigateToMessage(channelID: 23, postID: 3, threadID: 1) }] {
            XCTAssertTrue(window.makeFirstResponder(main)); try await settle(window)
            XCTAssertTrue(open()); await model.historyTask?.value; try await settle(window)
            XCTAssertEqual(model.threadRoot?.id, 1)
            XCTAssertTrue(window.firstResponder === editor("Reply", in: window), "The reply must not go to everyone")
        }
        XCTAssertTrue(window.makeFirstResponder(main)); try await settle(window)
        model.loadSelection(preservingThread: true, preservingViewport: true); await model.historyTask?.value; try await settle(window)
        XCTAssertTrue(window.firstResponder === main, "A refresh by the app does not move the keyboard")
    }

    func testNoShortcutSendsTheMainDraftAfterTheAppEndedTheThread() async throws {
        let model = try await model(), window = try await mount(model)
        model.draft = "Unfinished"
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 1 })); try await settle(window)
        model.replyDraft = "Half a reply"; try await settle(window)
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(23), "post_id": .integer(1)]))); try await settle(window)
        XCTAssertNil(model.threadRoot); XCTAssertTrue(model.threadEndedByItself)
        try press("\r", 36, .command, in: window); try await settle(window)
        XCTAssertEqual(model.draft, "Unfinished"); XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.create"))
        // A click in the message box is a choice, also for later.
        XCTAssertTrue(window.makeFirstResponder(editor("Message to", in: window))); try await settle(window)
        XCTAssertTrue(window.makeFirstResponder(nil)); try await settle(window)
        try press("\r", 36, .command, in: window)
        try await server.wait("sent") { server.calls.contains("SYNO.Chat.Post.create") }

        XCTAssertFalse(NativeChatPreviewModel.boxToSend(threadIsOpen: false, replyFocused: false, composerFocused: false, otherFieldFocused: false, keyboardWithheld: true).sends)
        XCTAssertTrue(NativeChatPreviewModel.boxToSend(threadIsOpen: false, replyFocused: false, composerFocused: true, otherFieldFocused: false, keyboardWithheld: true).sends)
    }

    func testTheShortcutStillSendsWhenTheMainBoxHadTheKeyboardAsTheThreadEnded() async throws {
        let model = try await model(), window = try await mount(model)
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 1 })); try await settle(window)
        XCTAssertTrue(window.makeFirstResponder(editor("Message to", in: window))); model.draft = "To everyone"; try await settle(window)
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(23), "post_id": .integer(1)]))); try await settle(window)
        XCTAssertNil(model.threadRoot)
        XCTAssertTrue(window.makeFirstResponder(nil)); try await settle(window)
        try press("\r", 36, .command, in: window)
        try await server.wait("sent") { server.calls.contains("SYNO.Chat.Post.create") }
    }

    func testDeletingTheFirstMessageYourselfGoesOnInTheConversation() async throws {
        let model = try await model(), window = try await mount(model), root = try XCTUnwrap(model.posts.first { $0.id == 1 })
        await model.openThread(root); try await settle(window)
        await model.delete(root); try await settle(window)
        XCTAssertTrue(model.deletedPostIDs.contains(1)); XCTAssertNil(model.threadRoot); XCTAssertFalse(model.threadEndedByItself)
        XCTAssertTrue(window.firstResponder === editor("Message to", in: window))
    }

    func testEscapeLeavesTheSearchAndClosesTheThreadOfAReadOnlyConversation() async throws {
        let model = try await model {
            $0.users.append(["user_id": 12, "username": "bob", "nickname": "Bob", "type": "human", "human_type": "dsm", "is_disabled": true])
            $0.channels[1] = SessionTestServer.channel(24, type: "anonymous", more: ["name": ""]); $0.members[24] = [10, 12]
        }
        let window = try await mount(model)
        model.selection = 24; await model.historyTask?.value; try await settle(window)
        try await server.wait("read only") { !model.selectedConversationIsWritable }
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 7 })); try await settle(window)
        let field = try await searchField(in: window)
        try press("\u{1b}", 53, in: window); try await settle(window)
        XCTAssertNil(field.currentEditor(), "The search lets the keyboard go")
        try press("\u{1b}", 53, in: window); try await settle(window)
        XCTAssertNil(model.threadRoot)
    }

    func testChosenPeopleKeepANotificationWaiting() async throws {
        let model = try await model()
        let snapshot = try await model.loadQuickSwitcher()
        let window = try await show(NativeNewConversationView.renderFixture(model: model, snapshot: snapshot, selected: [11], encrypted: false), width: 540, height: 680)
        XCTAssertEqual(model.unfinishedWork, .openEditor); XCTAssertFalse(model.hasUnsentDrafts, "Nothing was written")
        window.contentView = nil; try await settle(window)
        XCTAssertNil(model.unfinishedWork)
        let channel = try await show(NativeCreateChannelView(model: model, members: [11]), width: 520, height: 640)
        XCTAssertEqual(model.unfinishedWork, .openEditor)
        channel.contentView = nil
    }

    // MARK: Search results

    func testADeletedResultDoesNotShortenALongList() async throws {
        let model = try await model()
        func row(_ id: Int) -> [String: Any] { SessionTestServer.post(id, in: 24) }
        var ids = Array((101...300).reversed()), offsets: [Int] = []
        server.answers["SYNO.Chat.Post.search"] = { fields in
            let start = Int(fields["offset"] ?? "") ?? 0
            offsets.append(start)
            return ["search_results": ids.dropFirst(start).prefix(25).map(row), "total": 1000]
        }
        var saved = NativeSearchMemory.State()
        saved.query = "Message"; saved.searched = true; saved.activeChannelID = 24
        saved.activeQuery = .init(keyword: "Message", filters: .init())
        for start in stride(from: 0, to: 200, by: 25) {
            saved.pages.append(try await model.readableMessageSearchPage(query: "Message", channelID: 24, offset: start, hashtag: nil, filters: .init()))
        }
        XCTAssertEqual(saved.pages.rows.count, 200)
        ids += Array(1...100).reversed(); offsets = []
        model.searchMemory.remember(saved, revision: model.searchMemory.revision)
        let window = try await show(NativeMessageSearchView(model: model), width: 680, height: 640)
        XCTAssertEqual(offsets, [])
        ids.removeAll { $0 == 290 }
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(24), "post_id": .integer(290)])))
        try await server.wait("read again") { offsets.count >= 8 }
        try await settle(window)
        window.contentView = nil; try await settle(window)
        let rows = try XCTUnwrap(model.searchMemory.state).pages.rows.map(\.id)
        XCTAssertGreaterThanOrEqual(rows.count, 199, "The rows being read must not disappear")
        XCTAssertTrue(rows.contains(121)); XCTAssertFalse(rows.contains(290))
        XCTAssertEqual(Array(offsets.prefix(8)), Array(stride(from: 0, to: 200, by: 25)))
    }

    // MARK: Suggestions, links and dates

    func testInlineCodeDirectlyAfterAQuoteMarkIsCode() {
        func offers(_ text: String) -> Bool { ChatMentionCompletion.trigger(text: text, selection: NSRange(location: text.utf16.count, length: 0)) != nil }
        for text in [">`code @an", ">>>`code @an", ">>>>`code @an", ">>>quote\n>`code @an", "first\n>`code @an"] {
            XCTAssertFalse(offers(text), text)
            // The reader agrees: the closed text is one piece of code.
            let blocks = ChatMessageFormatting.blocks(text + "`"), last = blocks.last?.children?.last ?? blocks.last
            XCTAssertTrue(ChatMessageFormatting.inlineFragments(in: last?.text ?? "").contains { if case .code = $0 { return true }; return false }, text)
        }
        for text in [">>`code @an", "a>`code @an", "> it`s @an", ">`code` @an", ">>>`code` and\n>>`code @an"] { XCTAssertTrue(offers(text), text) }
        XCTAssertFalse(ChatMentionCompletion.allowsEmoji(after: ">`run "))
        XCTAssertTrue(ChatMentionCompletion.allowsEmoji(after: ">run "))
    }

    func testChoosingInsideANameReplacesTheRestOfIt() throws {
        func emoji(_ name: String, _ text: String, _ caret: Int) throws -> String {
            let selection = NSRange(location: caret, length: 0)
            let trigger = try XCTUnwrap(ChatMentionCompletion.trigger(text: text, selection: selection, marker: ":"))
            return ChatMentionCompletion.insert(try XCTUnwrap(ChatReactionKind(rawValue: name)), trigger: trigger, text: text, selection: selection).text
        }
        XCTAssertEqual(try emoji("smile", ":smil:", 5), ":smile:")
        XCTAssertEqual(try emoji("sweat_smile", ":smil: ok", 5), ":sweat_smile: ok")
        XCTAssertEqual(try emoji("rocket", ":rocke:", 4), ":rocket:")
        XCTAssertEqual(try emoji("rocket", ":rockhello:", 5), ":rocket:hello:", "Another word stays")
        XCTAssertEqual(try emoji("smile", ":smi:heart:", 4), ":smile::heart:", "The next emoji stays")
        XCTAssertEqual(try emoji("smile", ":smile:heart:", 6), ":smile::heart:")
        let person = try JSONDecoder().decode(ChatUser.self, from: Data(#"{"user_id":12,"username":"jsmith","nickname":"John Smith","type":"human"}"#.utf8))
        func mention(_ text: String, _ caret: Int) throws -> String? {
            let selection = NSRange(location: caret, length: 0), trigger = try XCTUnwrap(ChatMentionCompletion.trigger(text: text, selection: selection))
            return ChatMentionCompletion.insert(.person(person, inConversation: true), encrypted: false, trigger: trigger, text: text, selection: selection)?.text
        }
        XCTAssertEqual(try mention("@smith please look", 4), "@u:12 please look")
        XCTAssertEqual(try mention("@smiles please", 4), "@u:12 les please")
    }

    func testALinkFollowedByThousandsOfColonsStaysFast() {
        let text = "https://a.example/x" + String(repeating: ":", count: 20_000), start = CFAbsoluteTimeGetCurrent()
        let value = ChatMessageFormatting.inline(text)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 2)
        XCTAssertEqual(value.runs.compactMap(\.link).map(\.absoluteString), ["https://a.example/x"])
        for (text, link) in [("https://a.example/:smile:", "https://a.example/:smile:"), ("https://a.example/x: it", "https://a.example/x"),
                             ("https://a.example/a:b:", "https://a.example/a:b:"), ("https://a.example/::", "https://a.example/")] {
            XCTAssertEqual(ChatMessageFormatting.inline(text).runs.compactMap(\.link).map(\.absoluteString), [link], text)
        }
    }

    func testDatesWithATimeZoneOrAForeignMonthStayLinks() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Amsterdam"))
        func day(_ month: Int, _ day: Int, _ hour: Int = 12, year: Int = 2026) -> Date { calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))! }
        func meant(_ label: String, _ found: Date) -> Date? { ChatDateLinks.date(found, in: label, sent: day(12, 8, 9), now: day(12, 24), calendar: calendar) }
        XCTAssertEqual(meant("tomorrow at 3pm EST", day(12, 25, 21)), day(12, 9, 21))
        XCTAssertEqual(meant("15:00 CET", day(12, 24, 15)), day(12, 8, 15))
        for label in ["15 décembre 2030", "15. Dezember 2030", "15 de diciembre de 2030", "15 mei 2030"] { XCTAssertEqual(meant(label, day(12, 15, year: 2030)), day(12, 15, year: 2030), label) }
        for label in ["in 2 weeks at 2000", "next Friday at 3pm EST", "next Friday", "15 décembre"] { XCTAssertNil(meant(label, day(1, 1, year: 2027)), label) }
    }
}
