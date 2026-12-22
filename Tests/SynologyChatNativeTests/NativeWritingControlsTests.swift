import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Small input rules in the poll, hashtag, integration and emoji windows.
@MainActor final class NativeWritingControlsTests: XCTestCase {
    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func mount(_ view: some View, _ width: CGFloat, _ height: CGFloat) async throws -> (NSHostingView<AnyView>, NSWindow) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        addTeardownBlock { @MainActor in
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            host.rootView = AnyView(EmptyView()); window.orderOut(nil); window.contentView = nil; window.close()
        }
        try await settle(host)
        return (host, window)
    }
    private func settle(_ host: NSView) async throws { for _ in 0..<14 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) } }
    private func press(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23
        model.loadSelection()
        await model.historyTask?.value
        return model
    }

    func testReadableLimitsInMessages() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Localizable", withExtension: "strings", subdirectory: "en.lproj")
            ?? NativeLocalizedStrings.resourceBundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en"))
        let table = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
        XCTAssertGreaterThan(table.count, 1000)
        for value in table.values {
            XCTAssertNil(value.range(of: #"\b(to|within|than|of|least|most)\d"#, options: .regularExpression), value)
        }
        XCTAssertThrowsError(try NativeSnippetDraft(filename: String(repeating: "a", count: 256), content: "x").validated()) {
            XCTAssertEqual($0.localizedDescription, "Enter a filename of up to 255 bytes without folders or control characters.")
            XCTAssertNotNil(table[$0.localizedDescription])
        }
    }

    func testPollOptionIsRefusedBeforeItIsSentWhenItIsAlreadyThere() async throws {
        let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: Self.poll(more: ["add_option": true])))
        let poll = try XCTUnwrap(post.props?.vote)
        XCTAssertTrue(NativePollView.isDuplicate("  Tea ", in: poll))
        XCTAssertFalse(NativePollView.canAdd("Tea", to: poll))
        XCTAssertFalse(NativePollView.canAdd("   ", to: poll))
        XCTAssertFalse(NativePollView.isDuplicate("", in: poll))
        XCTAssertFalse(NativePollView.canAdd(String(repeating: "x", count: 121), to: poll))
        XCTAssertTrue(NativePollView.canAdd("Water", to: poll))
    }
    private static func poll(more: [String: Any] = [:]) -> [String: Any] {
        let options: [String: Any] = ["multiple": false, "anonymous": false, "add_option": false, "expire_at": 0].merging(more) { $1 }
        return ["post_id": 7, "channel_id": 23, "creator_id": 10, "type": "vote", "message": "Drink?", "thread_id": 0, "create_at": 1000, "update_at": 0,
                "props": ["vote": ["options": options, "state": "open", "choices": [["id": "a", "text": "Tea", "count": 0], ["id": "b", "text": "Coffee", "count": 0]]]]]
    }

    func testEditedPollAsksBeforeItIsClosed() async throws {
        let server = SessionTestServer()
        server.posts[23] = [Self.poll()]
        let model = try await connected(server)
        let post = try XCTUnwrap(model.posts.first), vote = try XCTUnwrap(post.props?.vote)
        let (host, window) = try await mount(NativePollComposer(model: model, channelID: 23, editing: .init(post: post, poll: vote)), 620, 740)
        let question = try XCTUnwrap(views(NativeComposerText.ComposerTextView.self, in: host).first { $0.string == "Drink?" })
        XCTAssertTrue(window.makeFirstResponder(question))
        question.keyDown(with: try press(53, "\u{1b}", in: window))
        try await settle(host)
        XCTAssertNil(window.attachedSheet, "Nothing changed, so nothing is asked")
        question.insertText("Which drink?", replacementRange: NSRange(location: 0, length: question.string.utf16.count))
        try await settle(host)
        question.keyDown(with: try press(53, "\u{1b}", in: window))
        try await settle(host)
        let alert = try XCTUnwrap(window.attachedSheet?.contentView)
        XCTAssertEqual(Set(views(NSButton.self, in: alert).map(\.title)), ["Keep editing", "Discard changes"])
        XCTAssertTrue(views(NSTextField.self, in: alert).contains { $0.stringValue == "Discard unsaved poll changes?" })
        // A save that lost its answer may already have changed the poll, so nothing is said about the server's copy.
        XCTAssertTrue(views(NSTextField.self, in: alert).contains { $0.stringValue == "Your unsaved changes to this poll will be discarded." })
        views(NSButton.self, in: alert).first { $0.title == "Keep editing" }?.performClick(nil)
        try await settle(host)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(question.string, "Which drink?", "The edit is still there")
        XCTAssertFalse(server.calls.contains { $0.contains("Vote") }, "Closing sends nothing")
    }

    func testLinkCardKeepsTheMessageMenuAndCopiesItsLinkInLists() async throws {
        let server = SessionTestServer()
        server.posts[23] = [SessionTestServer.post(7, in: 23).merging(["message": "See https://example.test/page", "props": ["safe_url": true],
            "url_props": [["url": "https://example.test/page", "title": "Synthetic preview", "description": "Fixture description", "hidden": false] as [String: Any]]]) { $1 }]
        let model = try await connected(server)
        let post = try XCTUnwrap(model.posts.first)
        model.handleLiveEvent(.init(name: "client.broadcast", payload: .object(["type": .string("setting.update"),
            "data": .object(["hide_post_url_preview": .bool(false)])])))
        XCTAssertEqual(model.linkPreviews(for: post).count, 1)
        func menuOnCard(_ view: some View) async throws -> [String] {
            let (host, window) = try await mount(view.frame(maxHeight: .infinity, alignment: .top), 640, 300)
            let marker = try XCTUnwrap(views(NativeMessageActionMarker.Marker.self, in: host).first { $0.kind == "link-open:0" })
            let card = marker.convert(marker.bounds, to: nil), point = NSPoint(x: card.midX, y: card.midY)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            var view = host.superview.flatMap { host.hitTest($0.convert(point, from: nil)) }
            while let current = view {
                if let menu = current.menu(for: event) { menu.delegate?.menuNeedsUpdate?(menu); return menu.items.map(\.title) }
                view = current.superview
            }
            return []
        }
        let row = try await menuOnCard(NativeMessageRow(post: post, model: model))
        XCTAssertTrue(Set(["Copy link", "Copy message", "Reply in thread"]).isSubset(of: row), "\(row)")
        let list = try await menuOnCard(NativeMessageSummary(post: post, model: model))
        XCTAssertEqual(list, ["Copy link"])
        // The menu of a notice is about the notice, so the card of the message inside it keeps its own.
        for event in ["thread.create", "post.pin"] {
            let notice = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: SessionTestServer.post(8, in: 23).merging([
                "type": "system", "message": "", "system_props": ["event": event, "trigger_user_id": 10, "post_id": 7] as [String: Any]]) { $1 }))
            XCTAssertEqual(notice.noticeReference?.postID, 7)
            model.posts = [post, notice]
            let card = try await menuOnCard(NativeMessageRow(post: notice, model: model))
            XCTAssertEqual(card, ["Copy link"], event)
        }
    }

    func testIntegrationEditorNoticesEveryKindOfUnsavedChange() {
        var original = ChatWebhookDraft(); original.nickname = "Build"
        XCTAssertFalse(NativeWebhooksView.isEdited(original, from: original, photo: nil, emoji: nil))
        XCTAssertTrue(NativeWebhooksView.isEdited(original, from: original, photo: Data([1]), emoji: nil))
        XCTAssertTrue(NativeWebhooksView.isEdited(original, from: original, photo: nil, emoji: .heart))
        var edited = original; edited.callbackURL = "https://example.test/hook"
        XCTAssertTrue(NativeWebhooksView.isEdited(edited, from: original, photo: nil, emoji: nil))
    }

    func testFileListSavesAndRemovesASavedFile() async throws {
        let server = SessionTestServer()
        var starred = false
        func file() -> [String: Any] {
            SessionTestServer.post(8, in: 23).merging(["type": "file", "message": "", "is_star": starred,
                "file_props": ["name": "plan.pdf", "size": 1200, "is_image": false]]) { $1 }
        }
        server.posts[23] = [file()]
        server.respond = { call, _ in
            switch call {
            case "SYNO.Chat.Post.star", "SYNO.Chat.Post.unstar": starred = call.hasSuffix(".star"); server.posts[23] = [file()]; return [:]
            case "SYNO.Chat.Post.search": return ["search_results": [file()], "total": 1]
            default: return nil
            }
        }
        let model = try await connected(server)
        let (host, window) = try await mount(NativeConversationLibrary(model: model, channelID: 23, close: {}).environment(\.accessibilityEnabled, true), 420, 520)
        // A scrolled list answers a hit test, but does not list its rows as children.
        func button(_ label: String) -> AnyObject? {
            for y in stride(from: 5, to: Int(host.bounds.height), by: 8) {
                for x in stride(from: 5, to: Int(host.bounds.width), by: 12) {
                    let point = window.convertPoint(toScreen: host.convert(NSPoint(x: x, y: y), to: nil))
                    guard let hit = host.accessibilityHitTest(point) as AnyObject?, hit.accessibilityRole?() == .button else { continue }
                    if hit.accessibilityLabel?() == label { return hit }
                }
            }
            return nil
        }
        for (label, next) in [("Save message", "Remove from saved messages"), ("Remove from saved messages", "Save message")] {
            try await server.wait(label) { host.layoutSubtreeIfNeeded(); return button(label)?.isAccessibilityEnabled?() == true }
            if let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("file-row-\(starred ? "saved" : "unsaved").png"))
            }
            _ = button(label)?.accessibilityPerformPress?()
            try await server.wait(next) { host.layoutSubtreeIfNeeded(); return button(next) != nil }
            XCTAssertNil(button(label))
        }
        XCTAssertEqual(server.calls.filter { $0.hasSuffix("star") }, ["SYNO.Chat.Post.star", "SYNO.Chat.Post.unstar"])
        XCTAssertNil(model.error)
    }

    func testHashtagSuggestionsMatchAndLeaveOutTagsAlreadyOnTheMessage() {
        let tags = ["release", "release-notes", "design", "re.lease", "relax", "rel1", "rel2", "rel3"]
        let found = NativePostHashtagsView.suggestions(for: "rel", from: tags, excluding: ["release"])
        XCTAssertEqual(found.count, 5)
        XCTAssertTrue(found.contains("release-notes"))
        XCTAssertFalse(found.contains("release"))
        XCTAssertFalse(found.contains("re.lease"), "It cannot be added to a message")
        XCTAssertFalse(found.contains("design"))
        XCTAssertEqual(NativePostHashtagsView.suggestions(for: "", from: tags, excluding: []), [])
        XCTAssertEqual(NativePostHashtagsView.suggestions(for: "design", from: tags, excluding: []), [], "Typed in full already")
    }

    func testHashtagFieldAddsTypedTagsAndSuggestionsWithTheKeyboard() async throws {
        let server = SessionTestServer()
        server.extraAPIs = ["SYNO.Chat.Channel.Hashtag", "SYNO.Chat.Post.Hashtag"]
        server.posts[23] = [SessionTestServer.post(7, in: 23)]
        var added: [String] = []
        server.respond = { call, fields in
            switch call {
            case "SYNO.Chat.Channel.Hashtag.list": return ["hashtags": ["release", "release-notes", "design"]]
            case "SYNO.Chat.Post.Hashtag.set":
                let tag = (try? JSONDecoder().decode(String.self, from: Data((fields["hashtag"] ?? "").utf8))) ?? ""
                added.append(tag)
                server.posts[23] = [SessionTestServer.post(7, in: 23).merging(["hashtags": added, "hashtags_additional": added.map { ["hashtag": $0, "user_id": 10] }]) { $1 }]
                return [:]
            default: return nil
            }
        }
        let model = try await connected(server)
        let (host, window) = try await mount(NativePostHashtagsView(model: model, post: try XCTUnwrap(model.posts.first)), 560, 480)
        try await settle(host)
        let field = try XCTUnwrap(views(NSTextField.self, in: host).first { $0.placeholderString == "Hashtag without #" })
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "The field is ready to type in")
        func type(_ text: String) async throws { editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count)); try await settle(host) }
        try await type("bad tag")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settle(host)
        XCTAssertEqual(added, [], "A tag with a space is not sent")
        try await type("new-topic")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await server.wait("typed tag") { added == ["new-topic"] }
        try await settle(host)
        XCTAssertEqual(field.stringValue, "")
        try await type("rel")
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        try await settle(host)
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
        if let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] {
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("hashtag-suggestions.png"))
        }
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await server.wait("suggestion") { added.count == 2 }
        XCTAssertEqual(added, ["new-topic", "release"])
        XCTAssertNotNil(window)
    }

    func testEmojiPickerKeepsItsRecentRowStillBetweenChoices() async throws {
        let preferences = ChatEmojiPreferences(defaults: nil)
        preferences.activate(scope: String(repeating: "a", count: 64))
        preferences.record(.thumbsUp); preferences.record(.heart); preferences.record(.smile)
        var chosen: [ChatReactionKind] = []
        let (host, _) = try await mount(NativeReactionPicker(title: "Insert emoji", preferences: preferences) { preferences.record($0); chosen.append($0) }, 380, 540)
        let field = try XCTUnwrap(views(NSSearchField.self, in: host).first)
        let coordinator = try XCTUnwrap(field.delegate as? NativeEmojiPickerSearchField.Coordinator)
        // The row reads smile, heart, thumbs up. Choosing heart makes it the most recent, but nothing moves until the picker opens again.
        for command in [NativeEmojiPickerNavigation.Command.down, .right, .submit, .right, .submit] {
            XCTAssertTrue(coordinator.parent.command(command)); try await settle(host)
        }
        XCTAssertEqual(chosen, [.heart, .thumbsUp])
        XCTAssertEqual(preferences.recent, [.thumbsUp, .heart, .smile])
    }
}
