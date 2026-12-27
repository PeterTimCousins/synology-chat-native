import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// People, hashtags and emoji in the scheduled message and poll editors.
@MainActor final class NativeSuggestionEditorTests: XCTestCase {
    private func editors(_ view: NSView) -> [NativeComposerText.ComposerTextView] {
        ((view as? NativeComposerText.ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(editors)
    }
    private func settle(_ host: NSView) async throws { for _ in 0..<14 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) } }
    private func mount(_ view: some View, _ size: NSSize) async throws -> (NSHostingView<AnyView>, NSWindow) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        addTeardownBlock { @MainActor in
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            host.rootView = AnyView(EmptyView()); window.orderOut(nil); window.contentView = nil; window.close()
        }
        try await settle(host)
        return (host, window)
    }
    private func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
    private func type(_ text: String, into editor: NSTextView, _ host: NSView) async throws {
        editor.insertText(text, replacementRange: editor.selectedRange()); try await settle(host)
    }
    private var jobs: [[String: Any]] = []
    private var ignoresWrites = false
    private var scheduled: [String: [String]] = [:]
    private func string(_ value: String?) -> String { (try? JSONDecoder().decode(String.self, from: Data((value ?? "").utf8))) ?? "" }

    private func connected() async throws -> (SessionTestServer, NativeChatPreviewModel) {
        let server = SessionTestServer()
        server.users += [["user_id": 20, "username": "jordan", "nickname": "Jordan Lee", "type": "human", "human_type": "dsm"],
                         ["user_id": 3, "nickname": "Weather", "type": "bot", "bot_type": "slash", "slash_props": ["cmd": "weather"]]]
        server.members = [23: [10, 20]]
        server.extraAPIs = ["SYNO.Chat.Channel.Hashtag", "SYNO.Chat.Post.Schedule", "SYNO.Chat.Post.Vote"]
        server.respond = { [weak self] call, fields in
            guard let self else { return nil }
            switch call {
            case "SYNO.Chat.Channel.Hashtag.list": return ["hashtags": ["release", "design"]]
            case "SYNO.Chat.Misc.ntp": return ["time": Date().timeIntervalSince1970 * 1000]
            case "SYNO.Chat.Post.Schedule.list": return ["schedule_posts": jobs]
            case "SYNO.Chat.Post.Schedule.create", "SYNO.Chat.Post.Schedule.set":
                let method = String(call.split(separator: ".").last!), id = Int(fields["cronjob_id"] ?? "") ?? 28
                scheduled[method, default: []].append(string(fields["message"]))
                if ignoresWrites { return ["cronjob_id": id] }
                jobs = [["cronjob_id": id, "message": string(fields["message"]), "send_at": Double(fields["send_at"] ?? "") ?? 0]]
                return ["cronjob_id": id]
            default: return nil
            }
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23
        return (server, model)
    }

    func testScheduledMessageSendsAPickedPersonAsAMentionAndAPickedHashtag() async throws {
        let (server, model) = try await connected()
        let (host, window) = try await mount(NativeScheduleComposer(model: model, channelID: 23), NSSize(width: 700, height: 570))
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await type("Hello @jor", into: editor, host)
        try await server.wait("people") { server.calls.contains("SYNO.Chat.Channel.Member.get") }
        try await settle(host)
        editor.keyDown(with: try key(36, "\r", in: window))
        try await settle(host)
        XCTAssertEqual(editor.string, "Hello @jordan ")
        try await type("#rel", into: editor, host)
        try await settle(host)
        editor.keyDown(with: try key(48, "\t", in: window))
        try await settle(host)
        editor.keyDown(with: try key(36, "\r", in: window))
        try await settle(host)
        XCTAssertEqual(model.retainedScheduleDraft(channelID: 23, entry: .independent)?.message, "Hello @u:20 #release ")
        XCTAssertTrue(host.performKeyEquivalent(with: try key(36, "\r", .command, in: window)))
        try await server.wait("scheduled") { self.scheduled["create"] != nil && !model.scheduleBusy }
        XCTAssertEqual(scheduled["create"], ["Hello @u:20 #release"])
    }

    func testEditingAScheduledMessageShowsTheNameAndSavesTheMention() async throws {
        let (server, model) = try await connected()
        let time = ((Date().timeIntervalSince1970 + 7200) / 60).rounded() * 60_000
        jobs = [["cronjob_id": 28, "message": "Ask @u:20", "send_at": time]]
        let job = ChatScheduledMessage(cronjob_id: 28, message: "Ask @u:20", send_at: time)
        let (host, window) = try await mount(NativeScheduleComposer(model: model, channelID: 23, editing: job), NSSize(width: 700, height: 570))
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertEqual(editor.string, "Ask @jordan")
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        try await type(" today", into: editor, host)
        XCTAssertTrue(host.performKeyEquivalent(with: try key(36, "\r", .command, in: window)))
        try await server.wait("saved") { self.scheduled["set"] != nil && !model.scheduleBusy }
        XCTAssertEqual(scheduled["set"], ["Ask @u:20 today"])
    }

    func testScheduledMessageOffersNoCommandsAndEscapeClosesTheListFirst() async throws {
        let (server, model) = try await connected()
        jobs = [["cronjob_id": 28, "message": "Before", "send_at": 4_000_000_000_000.0]]
        let job = ChatScheduledMessage(cronjob_id: 28, message: "Before", send_at: 4_000_000_000_000)
        let (host, window) = try await mount(NativeScheduleComposer(model: model, channelID: 23, editing: job), NSSize(width: 700, height: 570))
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.selectAll(nil)
        try await type("/we", into: editor, host)
        editor.keyDown(with: try key(36, "\r", in: window))
        try await settle(host)
        XCTAssertEqual(editor.string, "/we\n", "Return starts a new line; no command was offered")
        try await type("@jor", into: editor, host)
        try await server.wait("people") { server.calls.contains("SYNO.Chat.Channel.Member.get") }
        try await settle(host)
        XCTAssertFalse(window.performKeyEquivalent(with: try key(53, "\u{1b}", in: window)), "Cancel leaves Escape to the text while it is being edited")
        editor.keyDown(with: try key(53, "\u{1b}", in: window))
        try await settle(host)
        XCTAssertNil(window.attachedSheet, "The first Escape closes only the list")
        editor.keyDown(with: try key(53, "\u{1b}", in: window))
        try await settle(host)
        XCTAssertNotNil(window.attachedSheet, "The second asks before the change is discarded")
        XCTAssertEqual(editor.string, "/we\n@jor")
    }

    func testEscapeDoesNotOfferToDiscardAnEditThatIsBeingSaved() async throws {
        let (server, model) = try await connected()
        jobs = [["cronjob_id": 28, "message": "Before", "send_at": 4_000_000_000_000.0]]
        let job = ChatScheduledMessage(cronjob_id: 28, message: "Before", send_at: 4_000_000_000_000)
        let (host, window) = try await mount(NativeScheduleComposer(model: model, channelID: 23, editing: job), NSSize(width: 700, height: 570))
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.selectAll(nil)
        try await type("After", into: editor, host)
        let escape = try key(53, "\u{1b}", in: window), respond = server.respond
        var pressed = 0
        server.respond = { call, fields in
            if call == "SYNO.Chat.Post.Schedule.set" {
                XCTAssertTrue(window.firstResponder === editor, "Escape still reaches the text during the save")
                pressed += 1; editor.keyDown(with: escape)
            }
            return respond?(call, fields)
        }
        XCTAssertTrue(host.performKeyEquivalent(with: try key(36, "\r", .command, in: window)))
        try await server.wait("saved") { self.scheduled["set"] != nil && !model.scheduleBusy }
        try await settle(host)
        XCTAssertEqual(pressed, 1)
        XCTAssertEqual(scheduled["set"], ["After"])
        XCTAssertNil(window.attachedSheet, "The change has already been sent")
    }

    func testEscapeDoesNotOfferToDiscardASnippetThatIsBeingSent() async throws {
        let (server, model) = try await connected()
        XCTAssertTrue(model.canCreateSnippet())
        let (host, window) = try await mount(NativeSnippetComposer(model: model, channelID: 23, pastedDraft: .init(filename: "Example.swift", content: "let a = 1")), NSSize(width: 900, height: 720))
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await type("After", into: editor, host)
        let escape = try key(53, "\u{1b}", in: window)
        var pressed = 0
        let sending = model.$uploading.filter { $0 }.sink { _ in pressed += 1; editor.keyDown(with: escape) }
        defer { sending.cancel() }
        XCTAssertTrue(host.performKeyEquivalent(with: try key(36, "\r", .command, in: window)))
        try await server.wait("Escape") { pressed == 1 }
        XCTAssertNil(window.attachedSheet, "The snippet is already being sent")
    }

    func testUnconfirmedScheduleEditShowsNamesInsteadOfTokens() async throws {
        let (_, model) = try await connected()
        jobs = [["cronjob_id": 28, "message": "Ask @u:20", "send_at": 4_000_000_000_000.0]]
        ignoresWrites = true
        do {
            _ = try await model.saveScheduledMessage(channelID: 23, draft: .init(message: "Ask @u:20 and @u:10 :smile:", date: Date(timeIntervalSince1970: 4_000_000_060)),
                                                     editing: .init(cronjob_id: 28, message: "Ask @u:20", send_at: 4_000_000_000_000))
            XCTFail("An ignored edit was confirmed")
        } catch let error as ChatScheduleFailure { XCTAssertTrue(error.uncertain) }
        XCTAssertNotNil(model.scheduledEditAttempts[23]?[28])
        _ = try await renderEvidence(NativeScheduledMessagesView(model: model, channelID: 23), name: "schedule-unconfirmed", width: 720, height: 600)
    }

    func testTheLineBeingTypedStaysVisibleWhenTheListOpens() async throws {
        let (server, model) = try await connected()
        let (host, window) = try await mount(NativeScheduleComposer(model: model, channelID: 23), NSSize(width: 700, height: 570))
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await type((1...11).map { "Line \($0)\n" }.joined(), into: editor, host)
        try await type("@", into: editor, host)
        try await server.wait("people") { server.calls.contains("SYNO.Chat.Channel.Member.get") }
        try await settle(host); try await settle(host)
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        let glyph = layout.glyphRange(forCharacterRange: NSRange(location: editor.string.utf16.count - 1, length: 1), actualCharacterRange: nil)
        let line = layout.boundingRect(forGlyphRange: glyph, in: container).offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
        XCTAssertLessThan(editor.visibleRect.height, 100, "The list is open")
        XCTAssertTrue(editor.visibleRect.insetBy(dx: 0, dy: -4).contains(line), "\(line) is outside \(editor.visibleRect)")
    }

    func testPollQuestionTakesPlainNamesAndHashtags() async throws {
        let (server, model) = try await connected()
        let (host, window) = try await mount(NativePollComposer(model: model, channelID: 23), NSSize(width: 620, height: 740))
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertTrue(window.firstResponder === editor, "The question is ready to type in")
        try await type("Lunch with @jor", into: editor, host)
        try await server.wait("people") { server.calls.contains("SYNO.Chat.Channel.Member.get") }
        try await settle(host)
        editor.keyDown(with: try key(36, "\r", in: window))
        try await settle(host)
        try await type("#des", into: editor, host)
        try await settle(host)
        editor.keyDown(with: try key(48, "\t", in: window))
        editor.keyDown(with: try key(36, "\r", in: window))
        try await settle(host)
        XCTAssertEqual(model.pollDrafts[23]?.question, "Lunch with @jordan #design ")
        XCTAssertEqual(editor.string, "Lunch with @jordan #design ")
        // Typing a full name stays what was typed, as in the official client.
        try await type("@jordan ", into: editor, host)
        XCTAssertEqual(model.pollDrafts[23]?.question, "Lunch with @jordan #design @jordan ")
        editor.keyDown(with: try key(36, "\r", in: window))
        try await settle(host)
        XCTAssertEqual(model.pollDrafts[23]?.question, "Lunch with @jordan #design @jordan ", "Return does not add a line")
        XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.Vote.create"), "Return does not submit")
        XCTAssertFalse(window.firstResponder === editor, "Return continues with the first option")
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.keyDown(with: try key(48, "\t", in: window))
        try await settle(host)
        XCTAssertFalse(window.firstResponder === editor, "Tab moves to the next control")
    }

    func testPollQuestionOffersNoCommandsAndIsReadOnlyAfterVoting() async throws {
        let (_, model) = try await connected()
        let (host, window) = try await mount(NativePollComposer(model: model, channelID: 23), NSSize(width: 620, height: 740))
        let editor = try XCTUnwrap(editors(host).first)
        try await type("/wea", into: editor, host)
        editor.keyDown(with: try key(36, "\r", in: window))
        try await settle(host)
        XCTAssertEqual(model.pollDrafts[23]?.question, "/wea", "Return offers no commands and does not add a line")

        let options: [String: Any] = ["multiple": false, "anonymous": false, "add_option": false, "expire_at": 0]
        let voted = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: [
            "post_id": 5, "channel_id": 23, "creator_id": 10, "type": "vote", "message": "Drink?", "create_at": 1, "update_at": 0,
            "props": ["vote": ["options": options, "state": "open", "choices": [["id": "a", "text": "Tea", "count": 1], ["id": "b", "text": "Coffee", "count": 0]]]]]))
        let (second, _) = try await mount(NativePollComposer(model: model, channelID: 23, editing: .init(post: voted, poll: try XCTUnwrap(voted.props?.vote))), NSSize(width: 620, height: 740))
        let frozen = try XCTUnwrap(editors(second).first)
        XCTAssertEqual(frozen.string, "Drink?")
        XCTAssertFalse(frozen.isEditable)
    }

    func testSuggestionListsFitTheirEditors() async throws {
        let (_, model) = try await connected()
        for (name, view, size) in [("schedule-mentions", AnyView(NativeScheduleComposer(model: model, channelID: 23)), NSSize(width: 700, height: 570)),
                                   ("poll-mentions", AnyView(NativePollComposer(model: model, channelID: 23)), NSSize(width: 620, height: 740))] {
            let (host, window) = try await mount(view, size)
            let editor = try XCTUnwrap(editors(host).first)
            XCTAssertTrue(window.makeFirstResponder(editor))
            try await type("Hello @", into: editor, host); try await settle(host)
            let field = try XCTUnwrap(editor.enclosingScrollView)
            XCTAssertGreaterThan(field.frame.height, 20)
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
            if let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] {
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            }
        }
    }
}
