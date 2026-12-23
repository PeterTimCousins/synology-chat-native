import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// A thread opens beside its conversation, and both stay usable.
@MainActor final class NativeThreadPanelTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

    private var server = SessionTestServer()

    private func model(latest: [String: Any]? = nil) async throws -> NativeChatPreviewModel {
        func person(_ id: Int, _ name: String) -> [String: Any] {
            ["user_id": id, "username": name.lowercased(), "nickname": name, "type": "human", "human_type": "dsm", "status": "online"]
        }
        func message(_ id: Int, _ creator: Int, _ text: String, _ more: [String: Any] = [:]) -> [String: Any] {
            SessionTestServer.post(id, in: 23).merging(["creator_id": creator, "message": text, "create_at": 1_798_000_000_000 + id * 60_000]) { _, new in new }.merging(more) { _, new in new }
        }
        server = SessionTestServer()
        server.users = [person(10, "Sam"), person(11, "Ann"), person(12, "Benjamin Longname")]
        server.channels = [SessionTestServer.channel(23, more: ["name": "design-review", "purpose": "Weekly design review", "creator_id": 10]),
                           SessionTestServer.channel(24, type: "private", more: ["name": "release-planning"])]
        server.members = [23: [10, 11, 12], 24: [10, 11]]
        let first = message(1, 11, "Morning all. The new sidebar is ready to look at.", ["comment_count": 2]), second = message(4, 10, "Yes, on it now.", ["comment_count": 1])
        server.posts[23] = [latest].compactMap { $0 } + [message(6, 12, "Release notes are here.", ["update_at": 1_798_000_900_000]), second, first]
        for method in ["enter", "leave", "view"] { server.answers["SYNO.Chat.Channel." + method] = { _ in [:] } }
        server.answers["SYNO.Chat.Post.list"] = { fields in
            if let latest, fields["thread_id"] == "7" { return ["posts": [latest]] }
            switch fields["thread_id"] {
            case "1": return ["posts": [message(3, 10, "I will look after lunch.", ["thread_id": 1]), message(2, 12, "Looks good to me.", ["thread_id": 1, "update_at": 1_798_000_900_000]), first]]
            case "4": return ["posts": [message(5, 11, "Thank you!", ["thread_id": 4]), second]]
            default: return nil
            }
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func post(_ id: Int64, _ model: NativeChatPreviewModel) throws -> ChatPost { try XCTUnwrap(model.posts.first { $0.id == id }) }

    private func editors(_ view: NSView) -> [NativeComposerText.ComposerTextView] {
        ((view as? NativeComposerText.ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(editors)
    }
    private func editor(_ label: String, in window: NSWindow) -> NativeComposerText.ComposerTextView? {
        window.contentView.map(editors)?.first { $0.accessibilityLabel()?.hasPrefix(label) == true }
    }
    private func settle(_ window: NSWindow, _ rounds: Int = 20) async throws {
        for _ in 0..<rounds { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
    }
    private func mount(_ model: NativeChatPreviewModel, width: CGFloat = 1120) async throws -> NSWindow {
        let view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)).usingNativeMessageViewport()
        let window = KeyWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: 730), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = NSHostingView(rootView: view); window.orderBack(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil; window.close() }
        try await settle(window)
        return window
    }
    private func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }

    func testBothMessageBoxesFitAtEveryWindowWidth() async throws {
        let model = try await model()
        await model.openThread(try post(1, model))
        for width in [800, 960, 980, 1120, 1600] as [CGFloat] {
            let window = try await mount(model, width: width)
            XCTAssertNil(window.attachedSheet)
            let main = try XCTUnwrap(editor("Message to", in: window)), reply = try XCTUnwrap(editor("Reply", in: window))
            func frame(_ view: NSView) -> NSRect { (view.enclosingScrollView ?? view).convert((view.enclosingScrollView ?? view).bounds, to: nil) }
            XCTAssertLessThan(frame(main).maxX, frame(reply).minX, "\(width)")
            XCTAssertGreaterThan(frame(main).width, 180, "\(width)"); XCTAssertGreaterThan(frame(reply).width, 80, "\(width)")
            XCTAssertGreaterThanOrEqual(frame(main).minX, 0, "\(width)"); XCTAssertLessThanOrEqual(frame(reply).maxX, width, "\(width)")
            XCTAssertEqual(frame(main).minY, frame(reply).minY, accuracy: 1, "The boxes line up at \(width)")
            window.contentView = nil
        }
    }

    func testTheKeyboardFollowsTheThreadAndReturnsToTheConversation() async throws {
        let model = try await model(), window = try await mount(model)
        let main = try XCTUnwrap(editor("Message to", in: window))
        model.draft = "Unsent message"; try await settle(window)
        await model.openThread(try post(1, model)); try await settle(window)
        let reply = try XCTUnwrap(editor("Reply", in: window))
        XCTAssertTrue(window.firstResponder === reply)
        XCTAssertTrue(editor("Message to", in: window) === main, "The conversation is not built again"); XCTAssertEqual(main.string, "Unsent message")
        // Another thread takes its place, with its own draft.
        model.replyDraft = "For Ann"
        await model.openThread(try post(4, model)); try await settle(window)
        XCTAssertEqual(model.replies.map(\.id), [5]); XCTAssertEqual(model.replyDraft, "")
        XCTAssertTrue(window.firstResponder === editor("Reply", in: window))
        await model.openThread(try post(1, model)); try await settle(window)
        XCTAssertEqual(model.replyDraft, "For Ann")
        try press("\u{1b}", 53, in: window); try await settle(window)
        XCTAssertNil(model.threadRoot); XCTAssertNil(editor("Reply", in: window))
        XCTAssertTrue(window.firstResponder === main); XCTAssertEqual(model.draft, "Unsent message")
    }

    func testCommandReturnSendsOnlyWhatIsBeingWritten() async throws {
        let model = try await model(), window = try await mount(model)
        await model.openThread(try post(1, model)); try await settle(window)
        model.draft = "To everyone"; model.replyDraft = "To the thread"; try await settle(window)
        XCTAssertTrue(model.canSend); XCTAssertTrue(model.canReply)
        try press("\r", 36, .command, in: window)
        XCTAssertEqual(model.replyDraft, ""); XCTAssertEqual(model.draft, "To everyone")
        for _ in 0..<100 where model.sending { try await Task.sleep(nanoseconds: 15_000_000) }
        model.replyDraft = "Not yet"
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(editor("Message to", in: window)))); try await settle(window)
        XCTAssertTrue(model.canSend, "sending \(model.sending), error \(model.error ?? "none"), check \(model.needsDeliveryCheck)")
        try press("\r", 36, .command, in: window)
        XCTAssertEqual(model.draft, ""); XCTAssertEqual(model.replyDraft, "Not yet")
        XCTAssertNotNil(model.threadRoot)
    }

    func testAnEditGivesTheKeyboardBackToItsOwnSide() async throws {
        let model = try await model(), window = try await mount(model)
        await model.openThread(try post(1, model)); try await settle(window)
        for (id, inThread) in [(Int64(4), false), (3, true)] {
            let source = try XCTUnwrap((inThread ? model.replies : model.posts).first { $0.id == id })
            let owner = UUID(); model.beginMessageEditing(owner: owner, post: source)
            XCTAssertEqual(model.isEditingInThread, inThread); try await settle(window)
            model.endMessageEditing(owner: owner); try await settle(window)
            XCTAssertTrue(window.firstResponder === editor(inThread ? "Reply" : "Message to", in: window), inThread ? "reply" : "message")
        }
    }

    func testEscapeClosesASuggestionListBeforeTheThread() async throws {
        for reply in [false, true] {
            let model = try await model(), window = try await mount(model)
            await model.openThread(try post(1, model)); try await settle(window)
            let box = try XCTUnwrap(editor(reply ? "Reply" : "Message to", in: window))
            XCTAssertTrue(window.makeFirstResponder(box)); try await settle(window)
            box.insertText("@An", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(window)
            try press("\u{1b}", 53, in: window); try await settle(window)
            XCTAssertNotNil(model.threadRoot, reply ? "reply" : "message"); XCTAssertEqual(reply ? model.replyDraft : model.draft, "@An")
            try press("\u{1b}", 53, in: window); try await settle(window)
            XCTAssertNil(model.threadRoot, reply ? "reply" : "message")
        }
    }

    func testTheConversationKeepsReadingBesideItsThread() async throws {
        let model = try await model()
        await model.openThread(try post(1, model))
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        model.updateReadingVisibility(active: true, atBottom: true)
        for _ in 0..<100 where !server.calls.contains("SYNO.Chat.Channel.view") { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(server.calls.contains("SYNO.Chat.Channel.view"), "The conversation is marked read while its thread is open")
        XCTAssertEqual(model.visibleLocation(inThread: false)?.channelID, 23)
        XCTAssertEqual(model.visibleLocation(inThread: true)?.threadID, 1)
        XCTAssertTrue(model.canRefreshMessages)
        model.updateReadingVisibility(active: true, atBottom: false)
        XCTAssertNil(model.visibleLocation(inThread: false)); XCTAssertNotNil(model.visibleLocation(inThread: true))
    }

    func testNamesAndTimesStayOnOneLineInANarrowColumn() async throws {
        let model = try await model()
        func height(_ id: Int64, _ width: CGFloat) throws -> CGFloat {
            let row = NativeMessageRow(post: try post(id, model), model: model, showsReplyAction: false).frame(width: width).fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: row).fittingSize.height
        }
        XCTAssertEqual(try height(6, 380), try height(6, 900), accuracy: 1, "A long name and an edited mark do not wrap")
        XCTAssertEqual(NativeMessageActionSpace.reserved(132, in: 900), 132)
        XCTAssertEqual(NativeMessageActionSpace.reserved(132, in: 380), 40)
        XCTAssertEqual(NativeMessageActionSpace.reserved(0, in: 380), 0)
    }

    /// Processor time as a share of the time a message menu stays open.
    /// SwiftUI built its own menu again and again while it was open in a thread, and the app stopped responding.
    func testTheMenuOfAMessageIsBuiltOncePerClick() async throws {
        let snippet = SessionTestServer.post(7, in: 23).merging(["creator_id": 10, "message": "", "create_at": 1_798_000_960_000, "type": "file",
            "file_props": ["name": "answer.py", "is_image": false, "is_snippet": true, "size": 56, "snippet_preview": "def answer():\nreturn 42"]]) { _, new in new }
        let model = try await model(latest: snippet), window = try await mount(model)
        await model.openThread(try post(7, model)); try await settle(window)
        func rows(_ view: NSView) -> [NativeMessageHoverTracking.TrackingView] {
            ((view as? NativeMessageHoverTracking.TrackingView).map { [$0] } ?? []) + view.subviews.flatMap(rows)
        }
        func menu(at point: NSPoint) throws -> NSMenu? {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            var view = window.contentView?.hitTest(point)
            while let current = view { if let menu = current.menu(for: event) { return menu }; view = current.superview }
            return nil
        }
        let frames = rows(try XCTUnwrap(window.contentView)).map { $0.convert($0.bounds, to: nil) }
        let thread = try XCTUnwrap(frames.max { $0.minX < $1.minX }), main = try XCTUnwrap(frames.filter { $0.minX < thread.minX }.max { $0.minY < $1.minY })
        // The name line of each row, clear of its text and buttons.
        let inThread = try XCTUnwrap(try menu(at: NSPoint(x: thread.minX + 4, y: thread.maxY - 20)))
        let inMain = try XCTUnwrap(try menu(at: NSPoint(x: main.minX + 4, y: main.maxY - 20)))
        XCTAssertNil(try menu(at: NSPoint(x: main.midX, y: main.maxY + 20)), "The day above the first message has no message menu")
        XCTAssertTrue(inThread.items.contains { $0.title == "Open full snippet" }, "\(inThread.items.map(\.title))")
        XCTAssertTrue(inMain.items.contains { $0.title == "Reply in thread" }, "\(inMain.items.map(\.title))")
        for menu in [inThread, inMain] { XCTAssertNil(menu.delegate, "Nothing may change the menu while it is open") }

        let items = inThread.items
        model.objectWillChange.send(); try await settle(window)
        XCTAssertTrue(inThread.items.elementsEqual(items, by: ===))
        let server = server
        server.answers["SYNO.Chat.Post.star"] = { _ in
            let saved = snippet.merging(["is_star": true]) { $1 }
            server.posts[23]?[0] = saved; server.answers["SYNO.Chat.Post.list"] = { $0["thread_id"] == "7" ? ["posts": [saved]] : nil }
            return [:]
        }
        func choose(_ title: String) { inThread.performActionForItem(at: inThread.indexOfItem(withTitle: title)) }
        var saves: Int { server.calls.filter { $0.hasSuffix(".star") }.count }
        choose("Save message"); try await server.wait("saved") { saves == 1 }; try await settle(window)
        // The message is saved now, so the open menu's old "Save message" has nothing to do.
        choose("Save message"); try await settle(window); XCTAssertEqual(saves, 1)

        let last = try XCTUnwrap(try menu(at: NSPoint(x: thread.minX + 4, y: thread.maxY - 20)))
        model.closeThread(); try await settle(window)
        last.performActionForItem(at: last.indexOfItem(withTitle: "Pin message")); try await settle(window)
        XCTAssertFalse(server.calls.contains { $0.hasSuffix(".pin") }, "The thread is closed")
    }

    func testHoverButtonsLeaveTheControlsOfACardFreeInANarrowRow() async throws {
        let model = try await model()
        func markers(_ view: NSView) -> [NativeMessageActionMarker.Marker] {
            ((view as? NativeMessageActionMarker.Marker).map { [$0] } ?? []) + view.subviews.flatMap(markers)
        }
        func toolbar(_ more: [String: Any], width: CGFloat) async throws -> CGFloat {
            let values = SessionTestServer.post(90, in: 23).merging(more) { _, new in new }
            let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: values))
            var row = NativeMessageRow(post: post, model: model, isContinuation: true)
            row.fixtureShowActions = true
            let host = NSHostingView(rootView: row.frame(width: width))
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: 200), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
            defer { window.contentView = nil; window.close() }
            try await settle(window, 6)
            return try XCTUnwrap(markers(host).first { $0.kind == "toolbar" }).bounds.width
        }
        let file: [String: Any] = ["type": "file", "file_props": ["name": "notes.pdf", "is_image": false, "size": 100]]
        for (name, more) in ["file": file, "code": ["message": "```\nlet a = 1\n```"]] {
            let narrow = try await toolbar(more, width: 420), wide = try await toolbar(more, width: 900)
            XCTAssertLessThan(narrow, NativeMessageActionSpace.narrowSpace, name); XCTAssertGreaterThan(wide, 100, name)
        }
        let text = try await toolbar([:], width: 420)
        XCTAssertGreaterThan(text, 100, "Text keeps every button")
    }

    func testPicture() async throws {
        let model = try await model()
        await model.openThread(try post(1, model))
        for (name, width) in [("window-thread", 1120), ("window-thread-narrow", 800)] as [(String, CGFloat)] {
            for style in [ChatAppearanceStyle.dark, .light] {
                var view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)).usingNativeMessageViewport()
                view.fixtureStyle = style
                let image = try await renderEvidence(view, name: "\(name)-\(style == .dark ? "dark" : "light")", width: width, height: 720)
                XCTAssertGreaterThan(image.pixelsWide, 0)
            }
        }
    }
}
