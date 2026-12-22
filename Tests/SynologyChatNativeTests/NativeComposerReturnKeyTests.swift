import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeComposerReturnKeyTests: XCTestCase {
    private final class FocusedWindow: NSWindow { override var isKeyWindow: Bool { true } }
    private final class Values: ObservableObject {
        @Published var text = ""
        @Published var selection = NSRange(location: 0, length: 0)
        @Published var focused = true
        var submitted: [String] = []
        var cancels = 0
    }
    private struct Composer: View {
        let model: NativeChatPreviewModel
        @ObservedObject var values: Values
        var scheduled = false
        var clears = false
        var body: some View {
            NativeAutocompleteComposer(model: model, channelID: 23, text: $values.text, selection: $values.selection,
                focused: $values.focused, label: "Message", isScheduledMessage: scheduled, onSubmit: { values.submitted.append(values.text); if clears { values.text = "" } })
        }
    }
    private struct Caption: View {
        let model: NativeChatPreviewModel
        @ObservedObject var values: Values
        var body: some View {
            VStack {
                NativeCaptionField(model: model, channelID: 23, rootID: nil, text: $values.text, focused: $values.focused,
                                   placeholder: "Add a caption…", label: "Caption", cancel: { values.cancels += 1 })
                TextField("Next", text: .constant(""))
            }.padding()
        }
    }

    private func defaults() throws -> UserDefaults { ComposerTestDefaults() }
    private func model() throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":23,"name":"Synthetic","type":"channel","encrypted":false,"unread":0}"#.utf8))]
        model.directory = [try JSONDecoder().decode(ChatUser.self, from: Data(#"{"user_id":12,"username":"annexample","nickname":"Ann Example","type":"human"}"#.utf8))]
        model.selection = 23; model.connected = true; model.liveStatus = .live
        return model
    }
    private func key(_ code: UInt16, _ characters: String = "\r", flags: NSEvent.ModifierFlags = [], repeats: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: code)!
    }
    private func editors(_ view: NSView) -> [NativeComposerText.ComposerTextView] {
        ((view as? NativeComposerText.ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(editors)
    }
    private func mount<Content: View>(_ content: Content, _ defaults: UserDefaults) async throws -> (NSWindow, NativeComposerText.ComposerTextView) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(content.defaultAppStorage(defaults)))
        let window = FocusedWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 320), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        addTeardownBlock { @MainActor in host.rootView = AnyView(EmptyView()); window.contentView = nil; window.close() }
        try await settle(host)
        let editor = try XCTUnwrap(editors(host).first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        return (window, editor)
    }
    private func settle(_ view: NSView) async throws {
        for _ in 0..<10 { try await Task.sleep(nanoseconds: 15_000_000); view.layoutSubtreeIfNeeded() }
    }

    func testReturnFollowsThePreferenceInAMountedComposer() async throws {
        let defaults = try defaults(), values = Values()
        let (window, editor) = try await mount(Composer(model: try model(), values: values), defaults)
        editor.insertText("Hello", replacementRange: editor.selectedRange())
        editor.keyDown(with: key(36))
        XCTAssertEqual(values.submitted, ["Hello"], "Return sends unless it is turned off, as in other chat apps")
        XCTAssertEqual(values.text, "Hello")

        values.submitted = []
        defaults.set(false, forKey: NativeDesktopPreferences.returnSendsKey)
        try await settle(try XCTUnwrap(window.contentView))
        editor.keyDown(with: key(36))
        XCTAssertEqual(values.text, "Hello\n", "A choice made in Settings is kept")
        XCTAssertTrue(values.submitted.isEmpty)

        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        try await settle(try XCTUnwrap(window.contentView))
        editor.keyDown(with: key(36, flags: .shift))
        XCTAssertEqual(values.text, "Hello\n\n")
        XCTAssertTrue(values.submitted.isEmpty)
        editor.keyDown(with: key(36))
        editor.keyDown(with: key(36, repeats: true))
        editor.keyDown(with: key(76, "\u{3}"))
        XCTAssertEqual(values.submitted, ["Hello\n\n", "Hello\n\n"])
        XCTAssertEqual(values.text, "Hello\n\n")

        // An input method owns Return until its candidate is committed.
        editor.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.keyDown(with: key(36))
        XCTAssertEqual(values.submitted.count, 2)
    }

    func testAnOpenSuggestionTakesReturnBeforeSending() async throws {
        let defaults = try defaults(), values = Values()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        values.text = ":rock"; values.selection = NSRange(location: 5, length: 0)
        let (window, editor) = try await mount(Composer(model: try model(), values: values), defaults)
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        try await settle(try XCTUnwrap(window.contentView))
        editor.keyDown(with: key(36))
        XCTAssertTrue(values.submitted.isEmpty)
        XCTAssertNotEqual(values.text, ":rock")
        try await settle(try XCTUnwrap(window.contentView))
        editor.keyDown(with: key(36))
        XCTAssertEqual(values.submitted, [values.text])
    }

    func testKeysTypedRightAfterReturnBelongToTheNextMessage() async throws {
        let defaults = try defaults(), values = Values()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        let (window, editor) = try await mount(Composer(model: try model(), values: values, clears: true), defaults)
        editor.insertText("hello", replacementRange: editor.selectedRange())
        // No pause: SwiftUI has not updated the editor between these keys.
        editor.keyDown(with: key(36))
        for character in ["h", "i"] { editor.keyDown(with: key(4, character)) }
        XCTAssertEqual(values.submitted, ["hello"])
        XCTAssertEqual(values.text, "hi")
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertEqual(editor.string, "hi")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0))
    }

    func testEveryKindOfInputRightAfterReturnBelongsToTheNextMessage() async throws {
        let defaults = try defaults()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.clearContents(); board.setString("P", forType: .string)
        let none = NSRange(location: NSNotFound, length: 0)
        let inputs: [(String, String, (NativeComposerText.ComposerTextView) -> Void)] = [
            ("paste", "P", { XCTAssertTrue($0.readSelection(from: board, type: .string)) }),
            ("dictation or emoji palette", "😀", { $0.insertText("😀", replacementRange: none) }),
            ("undo", "", { $0.undo(nil) }),
            ("redo", "", { $0.redo(nil) }),
            ("delete", "", { $0.delete(nil) })
        ]
        for (name, expected, input) in inputs {
            let values = Values()
            let (window, editor) = try await mount(Composer(model: try model(), values: values, clears: true), defaults)
            editor.insertText("hello", replacementRange: editor.selectedRange())
            editor.keyDown(with: key(36))
            input(editor)
            XCTAssertEqual(values.text, expected, name)
            try await settle(try XCTUnwrap(window.contentView))
            XCTAssertEqual(editor.string, expected, name); XCTAssertEqual(values.submitted, ["hello"], name)
        }
    }

    func testPastingRightAfterAFailedSendKeepsTheReturnedText() async throws {
        let values = Values(), model = try model()
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        board.clearContents(); board.setString("P", forType: .string)
        let (window, editor) = try await mount(Composer(model: model, values: values), try defaults())
        editor.insertText("B", replacementRange: editor.selectedRange())
        values.text = "A\nB"
        model.returnedComposerText.send(.init(channelID: 23, rootID: nil, length: 2, before: "B"))
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        XCTAssertEqual(values.text, "A\nBP")
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertEqual(editor.string, "A\nBP")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 4, length: 0))
    }

    func testReturnedTextThatIsSentAgainDoesNotComeBack() async throws {
        let defaults = try defaults()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        for newer in ["B", ""] {
            let values = Values(), model = try model()
            let (window, editor) = try await mount(Composer(model: model, values: values, clears: true), defaults)
            editor.insertText(newer, replacementRange: editor.selectedRange())
            // No pause: the editor has not shown the returned text yet.
            values.text = newer.isEmpty ? "A" : "A\nB"
            model.returnedComposerText.send(.init(channelID: 23, rootID: nil, length: values.text.utf16.count - newer.utf16.count, before: newer))
            if !newer.isEmpty { editor.keyDown(with: key(7, "x")) }
            editor.keyDown(with: key(36))
            editor.keyDown(with: key(16, "y"))
            XCTAssertEqual(values.submitted, [newer.isEmpty ? "A" : "A\nBx"]); XCTAssertEqual(values.text, "y")
            try await settle(try XCTUnwrap(window.contentView))
            XCTAssertEqual(editor.string, "y")
        }
    }

    func testReturnedTextKeepsTheInsertionPointAndTextBeingComposed() async throws {
        let values = Values(), model = try model()
        let (window, editor) = try await mount(Composer(model: model, values: values), try defaults())
        func putBack(_ text: String) {
            let newer = values.text
            values.text = newer.isEmpty ? text : text + "\n" + newer
            model.returnedComposerText.send(.init(channelID: 23, rootID: nil, length: values.text.utf16.count - newer.utf16.count, before: newer))
        }
        editor.insertText("how", replacementRange: editor.selectedRange())
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        putBack("hello")
        // One key arrives before the editor shows the returned text.
        editor.keyDown(with: key(7, "x"))
        XCTAssertEqual(values.text, "hello\nhxow")
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertEqual(editor.string, "hello\nhxow")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 8, length: 0))

        editor.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        putBack("again")
        try await settle(try XCTUnwrap(window.contentView))
        editor.insertText("仮名", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(values.text, "again\nhello\nhx仮名ow")
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertEqual(editor.string, "again\nhello\nhx仮名ow")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 16, length: 0))

        values.text = ""; values.selection = NSRange(location: 0, length: 0)
        try await settle(try XCTUnwrap(window.contentView))
        putBack("hello")
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 0))
    }

    func testReturnWaitsForPeopleThatAreStillLoading() async throws {
        MentionHoldProtocol.reset()
        defer { MentionHoldProtocol.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MentionHoldProtocol.self]
        let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://mention-hold.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                    network: URLSession(configuration: config))
        try await api.discover()
        let model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false, notificationDefaults: nil)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":23,"name":"Synthetic","type":"channel","encrypted":false,"unread":0}"#.utf8))]
        model.selection = 23; model.connected = true; model.liveStatus = .live
        let defaults = try defaults(), values = Values()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        let (window, editor) = try await mount(Composer(model: model, values: values), defaults)
        let view = try XCTUnwrap(window.contentView)
        editor.insertText("can you check @zz", replacementRange: editor.selectedRange())
        editor.keyDown(with: key(36))
        try await settle(view)
        XCTAssertEqual(MentionHoldProtocol.held.count, 1, "The list is loading")
        editor.keyDown(with: key(36))
        XCTAssertEqual(values.submitted, [])
        XCTAssertEqual(values.text, "can you check @zz")
        MentionHoldProtocol.release()
        for _ in 0..<20 { try await settle(view); MentionHoldProtocol.release(); if MentionHoldProtocol.answered == 2 { break } }
        try await settle(view)
        editor.keyDown(with: key(36))
        XCTAssertEqual(values.submitted, ["can you check @zz"], "Nobody matches, so Return sends again")
    }

    #if DEBUG
    func testInlineEditUsesTheSameKeyAndDescribesIt() async throws {
        for returnSends in [false, true] {
            let defaults = try defaults(), model = try model(), owner = UUID()
            defaults.set(returnSends, forKey: NativeDesktopPreferences.returnSendsKey)
            let post = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":120,"channel_id":23,"creator_id":10,"message":"Original","type":"normal","create_at":1000}"#.utf8))
            model.posts = [post]
            model.beginMessageEditing(owner: owner)
            let row = NativeMessageRow(post: post, model: model).fixtureEditor(.init(owner: owner, text: "Original"))
            let (_, editor) = try await mount(row, defaults)
            editor.setSelectedRange(NSRange(location: 8, length: 0))
            editor.keyDown(with: key(36))
            // Nothing is saved here because this model has no account.
            XCTAssertEqual(editor.string, returnSends ? "Original" : "Original\n")
            XCTAssertEqual(editor.accessibilityHelp()?.contains("Command-Return saves"), !returnSends)
            XCTAssertEqual(editor.accessibilityHelp()?.contains("Return saves, Shift-Return"), returnSends)
        }
    }
    #endif

    func testScheduledTextAndCaptionsKeepReturnForNewLines() async throws {
        let defaults = try defaults()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        let scheduled = Values()
        let (_, schedule) = try await mount(Composer(model: try model(), values: scheduled, scheduled: true), defaults)
        XCTAssertNil(schedule.submitAction())
        let caption = Values()
        let (window, field) = try await mount(Caption(model: try model(), values: caption), defaults)
        field.insertText("One", replacementRange: field.selectedRange())
        field.keyDown(with: key(36))
        XCTAssertEqual(caption.text, "One\n")
        field.keyDown(with: key(48, "\t"))
        XCTAssertEqual(caption.text, "One\n", "Tab moves on instead of adding a tab")
        XCTAssertFalse(window.firstResponder === field)
    }

    func testCaptionShowsNamesAndNeverOpensCommandsOrAnEarlierMessage() async throws {
        let model = try model(), values = Values()
        values.text = "@u:12 see this"
        let (window, field) = try await mount(Caption(model: model, values: values), try defaults())
        XCTAssertEqual(field.string, "@annexample see this")
        XCTAssertEqual(values.text, "@u:12 see this")
        values.text = ""
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertFalse(field.completionShortcut(key(126, "")), "Up in an empty caption must not edit a message")
        field.insertText("/", replacementRange: field.selectedRange())
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertFalse(field.completionShortcut(key(36)), "No command suggestions")
        XCTAssertFalse(field.completionShortcut(key(53, "\u{1b}")))
        // A conversation change behind the dialog does not lock text the person owns.
        model.selection = nil
        XCTAssertTrue(field.acceptsInput())
    }

    func testSpellCheckingStartsOnAndRemembersTheMenuChoice() async throws {
        let defaults = try defaults(), values = Values()
        let composer = Composer(model: try model(), values: values)
        let (window, editor) = try await mount(VStack { composer; composer }, defaults)
        let second = try XCTUnwrap(editors(try XCTUnwrap(window.contentView)).last)
        XCTAssertFalse(second === editor)
        for view in [editor, second] {
            XCTAssertTrue(view.isContinuousSpellCheckingEnabled)
            XCTAssertFalse(view.isAutomaticSpellingCorrectionEnabled)
        }
        editor.toggleContinuousSpellChecking(nil)
        XCTAssertEqual(defaults.object(forKey: NativeDesktopPreferences.checksSpellingKey) as? Bool, false)
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertFalse(editor.isContinuousSpellCheckingEnabled)
        XCTAssertFalse(second.isContinuousSpellCheckingEnabled)
        let (_, reopened) = try await mount(composer, defaults)
        XCTAssertFalse(reopened.isContinuousSpellCheckingEnabled)
    }

    func testNamesAreNotMarkedAsSpellingMistakes() async throws {
        let values = Values()
        values.text = "@u:12 speling"
        let (_, editor) = try await mount(Composer(model: try model(), values: values), try defaults())
        let coordinator = try XCTUnwrap(editor.delegate as? NativeComposerText.Coordinator)
        let text = editor.string as NSString
        XCTAssertEqual(coordinator.textView(editor, shouldSetSpellingState: 1, range: text.range(of: "annexample")), 0)
        XCTAssertEqual(coordinator.textView(editor, shouldSetSpellingState: 1, range: text.range(of: "speling")), 1)
    }

    func testHintsAndEditMenuNameTheAvailableActions() throws {
        XCTAssertEqual(NativeReturnKeyHint.text(.send, returnSends: false), "⌘ Return to send")
        XCTAssertEqual(NativeReturnKeyHint.text(.send, returnSends: true), "Return to send")
        XCTAssertEqual(NativeReturnKeyHint.text(.reply, returnSends: false), "⌘ Return to reply")
        XCTAssertEqual(NativeReturnKeyHint.text(.reply, returnSends: true), "Return to reply")
        let edit = MenuBuilder.makeEditMenu(titles: NativeMenuText(native: true, language: .english, bundle: nil))
        let spelling = try XCTUnwrap(edit.item(withTitle: "Spelling and Grammar")?.submenu)
        XCTAssertEqual(spelling.item(withTitle: "Check Spelling While Typing")?.action, #selector(NSTextView.toggleContinuousSpellChecking(_:)))
    }

    func testSettingsExplainTheCurrentReturnKey() async throws {
        _ = NSApplication.shared
        let defaults = try defaults()
        let host = NSHostingView(rootView: VStack(alignment: .leading) { NativeComposerSettings() }.padding().frame(width: 520)
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().defaultAppStorage(defaults))
        func capture() async throws -> Data {
            host.setFrameSize(host.fittingSize)
            try await settle(host)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let before = try await capture()
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        let after = try await capture()
        XCTAssertNotEqual(before, after)
        XCTAssertGreaterThan(host.fittingSize.height, 80)
        if let path = ProcessInfo.processInfo.environment["NATIVE_COMPOSER_SETTINGS_EVIDENCE"] {
            try after.write(to: URL(fileURLWithPath: path))
        }
    }

    func testSharedCaptionDialogReplacesSeparateFields() async throws {
        let model = try model()
        model.draft = "@u:12 holiday photos"
        model.stageAttachments(["a.txt", "b.txt"].map { URL(fileURLWithPath: "/private/tmp/" + $0) })
        let batch = try XCTUnwrap(model.attachmentBatch)
        let host = NSHostingView(rootView: NativeAttachmentBatchView(model: model, batch: batch).defaultAppStorage(try defaults()))
        let window = FocusedWindow(contentRect: NSRect(x: -10000, y: -10000, width: 660, height: 560), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        try await settle(host)
        XCTAssertEqual(editors(host).count, 2)
        XCTAssertTrue(window.firstResponder === editors(host).first, "Typing starts in the first caption")
        batch.setSharesCaption(true)
        try await settle(host)
        let shared = try XCTUnwrap(editors(host).first)
        XCTAssertEqual(editors(host).count, 1)
        XCTAssertEqual(shared.string, "@annexample holiday photos")
        XCTAssertGreaterThan(shared.enclosingScrollView?.frame.width ?? 0, 500)
        if let path = ProcessInfo.processInfo.environment["NATIVE_CAPTION_LAYOUT_EVIDENCE"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
    }
}

/// Holds each catalogue answer until the test releases it.
private final class MentionHoldProtocol: URLProtocol {
    static var held: [MentionHoldProtocol] = []
    static var answered = 0
    static func reset() { held = []; answered = 0 }
    static func release() { let waiting = held; held = []; answered += waiting.count; waiting.forEach { $0.answer() } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        if request.url!.lastPathComponent == "SYNO.API.Info" { answer() } else { DispatchQueue.main.async { Self.held.append(self) } }
    }
    private func answer() {
        let data: [String: Any]
        switch request.url!.lastPathComponent {
        case "SYNO.API.Info":
            data = Dictionary(uniqueKeysWithValues: ["SYNO.Chat.User", "SYNO.Chat.Channel.Member"].map {
                ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 8, "requestFormat": "JSON"] as [String: Any])
            })
        case "SYNO.Chat.Channel.Member": data = ["user_ids": [12]]
        default: data = ["users": [["user_id": 12, "username": "annexample", "nickname": "Ann Example", "type": "human"]]]
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: ["success": true, "data": data]))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Observable preferences that never reach the disk. Even a removed suite leaves a file behind.
final class ComposerTestDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey name: String) -> Any? { values[name] }
    override func bool(forKey name: String) -> Bool { values[name] as? Bool ?? false }
    override func string(forKey name: String) -> String? { values[name] as? String }
    override func set(_ value: Any?, forKey name: String) {
        willChangeValue(forKey: name)
        values[name] = value
        didChangeValue(forKey: name)
    }
    override func set(_ value: Bool, forKey name: String) { set(value as Any?, forKey: name) }
    override func removeObject(forKey name: String) { set(nil as Any?, forKey: name) }
}
