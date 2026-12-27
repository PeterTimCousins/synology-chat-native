import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class SwarmWritingTests: XCTestCase {
    // MARK: Formatting buttons

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &+ 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
    private static let pieces = ["word", "two words", "file_name", "2*3", "a~b", "*bold*", "_*both*_", "_soft *mix* end_", "~gone~", "`code`", "`a*b`",
                                 "@u:12", "@here", "#topic", "#topic,", ":smile:", "https://example.test/a_b", "https://example.test/x).", "www.example.test/a_b",
                                 "<https://example.test|label>", "👩‍💻", "é", "\\", "\\*", "*", "_", "`", "end.", "(in)", "’s", "`x`tail", "**", "_ _", "it`s", ":D", "研究"]
    private static let lines = ["", "", "", "", "> ", "* ", ">", ">>> "]
    private func draft(_ random: inout Random) -> String {
        var text = ""
        for _ in 0..<Int.random(in: 1...3, using: &random) {
            if !text.isEmpty { text += "\n" }
            if Int.random(in: 0..<14, using: &random) == 0 { text += "```\nlet a = *b*\n```"; continue }
            text += Self.lines.randomElement(using: &random)!
            for index in 0..<Int.random(in: 0...4, using: &random) {
                if index > 0 { text += [" ", " ", " ", "  ", ""].randomElement(using: &random)! }
                text += Self.pieces.randomElement(using: &random)!
            }
        }
        return text
    }
    private func kinds(_ text: String) -> [ChatMessageFormatting.Block.Kind] {
        func all(_ block: ChatMessageFormatting.Block) -> [ChatMessageFormatting.Block.Kind] { [block.kind] + (block.children ?? []).flatMap(all) }
        return ChatMessageFormatting.blocks(text).flatMap(all)
    }
    private func shown(_ text: String) -> String { ChatMessageFormatting.plainText(text, mentions: [12: "Ann Example"]) }

    func testEveryStyleButtonUndoesItselfAndAddsOnlyItsStyleOverGeneratedSelections() {
        var random = Random(state: 20261224), changed = 0, refused = 0
        // The shortest draft that breaks each rule is the useful one to read.
        var broken: [String: String] = [:]
        func check(_ holds: Bool, _ rule: String, _ context: String) {
            if !holds, broken[rule].map({ $0.count > context.count }) ?? true { broken[rule] = context }
        }
        for round in 0..<2500 {
            let text = draft(&random), source = text as NSString
            let first = Int.random(in: 0...source.length, using: &random), second = Int.random(in: 0...source.length, using: &random)
            let wanted = NSRange(location: min(first, second), length: round % 5 == 0 ? 0 : abs(first - second))
            guard ChatComposerEdit.validRange(wanted, in: text) != nil else { continue }
            let atCaret = source.substring(with: wanted).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            for style in ChatComposerEdit.Style.allCases {
                let active = ChatComposerFormatContext.activeStyles(text: text, selection: wanted).contains(style)
                let edit = ChatComposerEdit.format(style, text: text, selection: wanted)
                var context = "\(style) on \(text.debugDescription) at \(wanted) gave \(edit.text.debugDescription) \(edit.selection)"
                check(ChatComposerEdit.validRange(edit.selection, in: edit.text) != nil, "The selection stays valid", context)
                guard edit.text != text else { refused += 1; continue }
                changed += 1
                if let marker = style.marker {
                    let others = { (value: String) in value.filter { !"\\ ".contains($0) && String($0) != marker } }
                    check(others(edit.text) == others(text), "Only marks of this style change", context)
                    let code = { (value: String) in self.kinds(value).filter { $0 == .code } }
                    check(atCaret ? code(edit.text) == code(text) : kinds(edit.text) == kinds(text), "Lines keep their kind", context)
                }
                guard !atCaret, !active else { continue }
                if style.marker != nil, style != .code { check(shown(edit.text) == shown(text), "The reader shows the same words", context) }
                check(ChatComposerFormatContext.activeStyles(text: edit.text, selection: edit.selection).contains(style), "The button is lit afterwards", context)
                let back = ChatComposerEdit.format(style, text: edit.text, selection: edit.selection)
                context += ", then \(back.text.debugDescription)"
                // A list mark takes the place of a quote mark, and joining two styled stretches takes both off.
                let touched = ChatComposerFormatContext.parse(text).spans.contains { $0.style == style && NSIntersectionRange($0.content, wanted).length > 0 }
                let prefixed = (style == .quote || style == .bullet) && text.split(separator: "\n").contains { $0.hasPrefix(">") || $0.hasPrefix("* ") }
                // A backslash that was typed in front of a mark cannot be told from one that the button added, so it can go too.
                let bare = { (value: String) in value.replacingOccurrences(of: "\\", with: "") }
                if !touched, !prefixed { check(text.contains("\\") ? bare(back.text) == bare(text) : back.text == text, "Off after on restores the text", context) }
            }
        }
        for (rule, example) in broken { XCTFail(rule + ": " + example) }
        XCTAssertGreaterThan(changed, 2000); XCTAssertGreaterThan(refused, 100)
    }

    func testStyleButtonsActOnWholeWordsAndLeaveOrdinaryCharactersAlone() {
        func on(_ style: ChatComposerEdit.Style, _ text: String, _ part: String) -> String {
            ChatComposerEdit.format(style, text: text, selection: (text as NSString).range(of: part)).text
        }
        XCTAssertEqual(on(.bold, "unhappy people", "happy"), "*unhappy* people")
        XCTAssertEqual(on(.italic, "see file_name now", "file_name"), "see _file\\_name_ now")
        XCTAssertEqual(on(.bold, "2*3 and 4*5", "3 and 4"), "*2\\*3 and 4\\*5*")
        XCTAssertEqual(on(.code, "ask @u:12 now", "ask @u:12 now"), "`ask` @u:12 `now`")
        XCTAssertEqual(on(.code, "a *word* b", "word"), "a `*word*` b")
        XCTAssertEqual(on(.bold, "one", "one"), "*one*")
        XCTAssertEqual(on(.bold, "*one* two", "*one* two"), "*one* *two*")
        // A caret in a word styles the word, and takes the style off again.
        let caret = ChatComposerEdit.format(.bold, text: "one two", selection: NSRange(location: 5, length: 0))
        XCTAssertEqual(caret.text, "one *two*")
        XCTAssertEqual(ChatComposerEdit.format(.bold, text: caret.text, selection: caret.selection).text, "one two")
        // Nothing changes inside code or a link.
        for text in ["`one two`", "https://example.test/one"] {
            XCTAssertEqual(ChatComposerEdit.format(.bold, text: text, selection: NSRange(location: 4, length: 0)).text, text)
        }
    }

    func testCodeBlockTakesWholeLinesAndShowsNamesInsteadOfNumbers() {
        let text = "first\nask @u:12 now\nlast", part = (text as NSString).range(of: "@u:12")
        let plain = ChatComposerEdit.format(.codeBlock, text: text, selection: part)
        XCTAssertEqual(plain.text, "first\n```\nask @u:12 now\n```\nlast")
        XCTAssertEqual(ChatComposerEdit.format(.codeBlock, text: plain.text, selection: plain.selection).text, text)
        let named = ChatComposerEdit.format(.codeBlock, text: text, selection: part, names: [12: "Ann Example"])
        XCTAssertEqual(named.text, "first\n```\nask @Ann Example now\n```\nlast")
        XCTAssertEqual((named.text as NSString).substring(with: named.selection), "@Ann Example")
        XCTAssertEqual(ChatComposerEdit.format(.quote, text: "* item", selection: NSRange(location: 3, length: 0)).text, "> item")
        let fence = "```\ncode\n```"
        for style in [ChatComposerEdit.Style.quote, .bullet, .bold] {
            XCTAssertEqual(ChatComposerEdit.format(style, text: fence, selection: NSRange(location: 5, length: 2)).text, fence)
        }
    }

    /// The system's unique names can meet in test processes that run side by side.
    private func pasteboard() -> NSPasteboard { NSPasteboard(name: .init("swarm-writing-" + UUID().uuidString)) }

    // MARK: Suggestions

    func testChoosingInFrontOfAWordKeepsTheWord() throws {
        let person = try JSONDecoder().decode(ChatUser.self, from: Data(#"{"user_id":12,"username":"ann.example","nickname":"Ånn Example","type":"human"}"#.utf8))
        func mention(_ text: String, _ caret: Int) throws -> String? {
            let selection = NSRange(location: caret, length: 0)
            let trigger = try XCTUnwrap(ChatMentionCompletion.trigger(text: text, selection: selection))
            return ChatMentionCompletion.insert(.person(person, inConversation: true), encrypted: false, trigger: trigger, text: text, selection: selection)?.text
        }
        XCTAssertEqual(try mention("@annworld", 4), "@u:12 world")
        XCTAssertEqual(try mention("@annex", 4), "@u:12 ex", "Not a name of this person")
        XCTAssertEqual(try mention("@ann.example", 4), "@u:12 ")
        XCTAssertEqual(try mention("@ann\nnext", 4), "@u:12 \nnext")
        func hashtag(_ text: String, _ caret: Int) throws -> String? {
            let selection = NSRange(location: caret, length: 0)
            let trigger = try XCTUnwrap(ChatMentionCompletion.trigger(text: text, selection: selection, marker: "#"))
            return ChatMentionCompletion.insert(hashtag: "release", trigger: trigger, text: text, selection: selection)?.text
        }
        XCTAssertEqual(try hashtag("#relword", 4), "#release word")
        XCTAssertEqual(try hashtag("#release", 4), "#release ")
        let emoji = try XCTUnwrap(ChatReactionKind(rawValue: "rocket")), caret = NSRange(location: 5, length: 0)
        let trigger = try XCTUnwrap(ChatMentionCompletion.trigger(text: ":rockhello", selection: caret, marker: ":"))
        XCTAssertEqual(ChatMentionCompletion.insert(emoji, trigger: trigger, text: ":rockhello", selection: caret).text, ":rocket:hello")
    }

    func testCommandChosenInFrontOfItsArgumentKeepsTheArgument() throws {
        let command = try XCTUnwrap(ChatSlashCommand.catalogue(users: [], encrypted: false).first { $0.name == "help" }), caret = NSRange(location: 3, length: 0)
        let trigger = try XCTUnwrap(ChatSlashSyntax.completionTrigger(text: "/heworld", selection: caret))
        XCTAssertEqual(ChatSlashSyntax.insert(command, trigger: trigger, text: "/heworld", selection: caret)?.text, "/help world")
        let other = try XCTUnwrap(ChatSlashSyntax.completionTrigger(text: "/hello", selection: caret))
        XCTAssertEqual(ChatSlashSyntax.insert(command, trigger: other, text: "/hello", selection: caret, known: ["hello"])?.text, "/help ")
    }

    private final class FocusedWindow: NSWindow { override var isKeyWindow: Bool { true } }
    private final class Values: ObservableObject {
        @Published var text = ""
        @Published var selection = NSRange(location: 0, length: 0)
        @Published var focused = true
        var submitted: [String] = []
    }
    private struct Composer: View {
        let model: NativeChatPreviewModel
        @ObservedObject var values: Values
        var scheduled = false
        var body: some View {
            VStack {
                NativeAutocompleteComposer(model: model, channelID: 23, text: $values.text, selection: $values.selection,
                    focused: $values.focused, label: "Message", isScheduledMessage: scheduled, onSubmit: { values.submitted.append(values.text) })
                TextField("Next", text: .constant(""))
            }
        }
    }
    private func model() throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":23,"name":"Synthetic","type":"channel","encrypted":false,"unread":0}"#.utf8))]
        model.directory = try [#"{"user_id":12,"username":"annexample","nickname":"Ann Example","type":"human"}"#, #"{"user_id":13,"username":"ann","nickname":"Ann Example","type":"human"}"#]
            .map { try JSONDecoder().decode(ChatUser.self, from: Data($0.utf8)) }
        model.selection = 23; model.connected = true; model.liveStatus = .live
        return model
    }
    private func key(_ code: UInt16, _ characters: String = "\r", flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }
    private func editors(_ view: NSView) -> [NativeComposerText.ComposerTextView] {
        ((view as? NativeComposerText.ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(editors)
    }
    private func settle(_ view: NSView) async throws {
        for _ in 0..<8 { try await Task.sleep(nanoseconds: 15_000_000); view.layoutSubtreeIfNeeded() }
    }
    private func mount(_ content: some View, _ defaults: UserDefaults = ComposerTestDefaults()) async throws -> (NSWindow, NativeComposerText.ComposerTextView) {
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

    func testReturnSendsOrdinaryTextThatOnlyLooksLikeAName() async throws {
        for text in [":D", "see you :o", "Room:A", "#1", "#brandnew", "@", "at 10:30"] {
            let values = Values()
            let (window, editor) = try await mount(Composer(model: try model(), values: values))
            editor.insertText(text, replacementRange: editor.selectedRange())
            try await settle(try XCTUnwrap(window.contentView))
            editor.keyDown(with: key(36))
            XCTAssertEqual(values.submitted, [text], "Return after \(text)")
            XCTAssertEqual(values.text, text)
        }
    }

    func testReturnChoosesAfterMovingInTheList() async throws {
        let values = Values()
        let (window, editor) = try await mount(Composer(model: try model(), values: values))
        editor.insertText(":D", replacementRange: editor.selectedRange())
        try await settle(try XCTUnwrap(window.contentView))
        editor.keyDown(with: key(48, "\t"))
        try await settle(try XCTUnwrap(window.contentView))
        editor.keyDown(with: key(36))
        XCTAssertTrue(values.submitted.isEmpty)
        XCTAssertNotEqual(values.text, ":D")
        XCTAssertTrue(values.text.hasPrefix(":") && values.text.hasSuffix(":"), values.text)
    }

    func testVoiceOverHearsTheListAndEachChoice() async throws {
        var heard: [String] = []
        NativeAnnouncement.onPost = { heard.append($0) }
        defer { NativeAnnouncement.onPost = nil }
        let values = Values()
        let (window, editor) = try await mount(Composer(model: try model(), values: values))
        editor.insertText(":rock", replacementRange: editor.selectedRange())
        for _ in 0..<40 where heard.isEmpty { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertEqual(heard.count, 1)
        XCTAssertTrue(heard.first?.hasPrefix("Emoji suggestions, ") == true, "\(heard)")
        XCTAssertTrue(heard.first?.contains("Insert emoji") == true, "\(heard)")
        editor.keyDown(with: key(48, "\t"))
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertEqual(heard.count, 2)
        XCTAssertTrue(heard.last?.hasPrefix("Insert emoji") == true, "\(heard)")
    }

    func testTabLeavesAScheduledMessageAndAFormField() async throws {
        let values = Values()
        let (window, editor) = try await mount(Composer(model: try model(), values: values, scheduled: true))
        editor.insertText("One", replacementRange: editor.selectedRange())
        editor.keyDown(with: key(48, "\t"))
        XCTAssertEqual(values.text, "One")
        XCTAssertFalse(window.firstResponder === editor)
    }

    func testPollQuestionStaysOneLine() throws {
        var draft = ChatPollDraft()
        draft.question = " Lunch\n\r\n tomorrow? "
        draft.choices = [.init(text: "Yes"), .init(text: "No")]
        XCTAssertEqual(try draft.validated().question, "Lunch tomorrow?")
    }

    func testCutAndPastedMentionKeepsThePersonWhenNamesAreEqual() async throws {
        let values = Values(), names: [Int64: String] = [12: "Ann Example", 13: "Ann Example"]
        values.text = "ask @u:13 now"
        let field = NativeComposerText(text: Binding(get: { values.text }, set: { values.text = $0 }), selection: Binding(get: { values.selection }, set: { values.selection = $0 }),
                                       focused: .constant(false), label: "Message", mentionNames: names, editorTarget: .init())
        let coordinator = field.makeCoordinator()
        let editor = try XCTUnwrap(field.makeComposerView(coordinator: coordinator).documentView as? NativeComposerText.ComposerTextView)
        let board = pasteboard()
        defer { board.releaseGlobally() }
        XCTAssertEqual(editor.string, "ask @Ann Example now")
        editor.setSelectedRange((editor.string as NSString).range(of: "@Ann Example"))
        XCTAssertTrue(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), "@Ann Example")
        editor.setSelectedRange(NSRange(location: 0, length: 3))
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        XCTAssertEqual(editor.string, "@Ann Example @Ann Example now")
        XCTAssertEqual(NativeComposerTokens(editor.attributedString()).source, "@u:13 @u:13 now")
        // Glued to a word the number would show, so the visible name is pasted.
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        XCTAssertTrue(editor.string.hasSuffix("now@Ann Example"), editor.string)
        // Another account can know someone else under this number.
        XCTAssertNil(NativeDraftPasteboard.read(from: board, names: [13: "Someone Else"]))
    }

    func testPastedEmojiNamesAreSentInTheirKnownSpelling() throws {
        let values = Values()
        let field = NativeComposerText(text: Binding(get: { values.text }, set: { values.text = $0 }), selection: .constant(NSRange(location: 0, length: 0)),
                                       focused: .constant(false), label: "Message", editorTarget: .init())
        let editor = try XCTUnwrap(field.makeComposerView(coordinator: field.makeCoordinator()).documentView as? NativeComposerText.ComposerTextView)
        let board = pasteboard()
        defer { board.releaseGlobally() }
        board.setString("Hi :Smile: `:Smile:`", forType: .string)
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        XCTAssertEqual(NativeComposerTokens(editor.attributedString()).source, "Hi :smile: `:Smile:`")
    }

    func testSubstitutionChoicesAreKept() async throws {
        let defaults = ComposerTestDefaults(), values = Values()
        let (window, editor) = try await mount(Composer(model: try model(), values: values), defaults)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled)
        editor.toggleAutomaticQuoteSubstitution(nil)
        editor.toggleAutomaticSpellingCorrection(nil)
        try await settle(try XCTUnwrap(window.contentView))
        XCTAssertTrue(editor.isAutomaticQuoteSubstitutionEnabled)
        let (_, reopened) = try await mount(Composer(model: try model(), values: Values()), defaults)
        XCTAssertTrue(reopened.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertTrue(reopened.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(reopened.isAutomaticDashSubstitutionEnabled)
    }

    func testABracketOrApostropheMarkDoesNotTurnSuggestionsOff() {
        for text in ["[see @an", "it`s @an", "[ ] @an"] {
            XCTAssertNotNil(ChatMentionCompletion.trigger(text: text, selection: NSRange(location: text.utf16.count, length: 0)), text)
        }
        for text in ["`code @an", "``` @an"] {
            XCTAssertNil(ChatMentionCompletion.trigger(text: text, selection: NSRange(location: text.utf16.count, length: 0)), text)
        }
    }

    // MARK: Names instead of numbers

    func testNamesReplaceNumbersWhereverTextLeavesTheMessage() async throws {
        let names: [Int64: String] = [12: "Ann Example"]
        XCTAssertEqual(ChatMentions.named("*ask* @u:12, or @u:99 `@u:12`\n> @u:12", names: names), "*ask* @Ann Example, or @u:99 `@u:12`\n> @Ann Example")
        XCTAssertEqual(ChatMentions.named("no codes", names: names), "no codes")
        let model = try model(), board = pasteboard()
        defer { board.releaseGlobally() }
        let post = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":9,"channel_id":23,"creator_id":12,"type":"normal","message":"*Hi* @u:12","create_at":2000,"delete_at":0}"#.utf8))
        model.posts = [post]
        model.copyMessage(post, account: model.accountGeneration, to: board)
        let name = try XCTUnwrap(model.mentionNames[12])
        XCTAssertEqual(board.string(forType: .string), "*Hi* @" + name)
        XCTAssertEqual(NativeDraftPasteboard.read(from: board, names: model.mentionNames), "*Hi* @u:12")
        let deleted = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":10,"channel_id":23,"creator_id":1,"type":"system","message":"","create_at":2000,"delete_at":0,"system_props":{"event":"post.delete","trigger_user_id":13,"extra":{"channel":{"channel_id":23,"encrypted":false},"post":{"message":"ask @u:12"}}}}"#.utf8))
        let notice = model.systemEventText(deleted)
        XCTAssertFalse(notice.contains("@u:12"), notice)
    }

    // MARK: Search by name

    func testNamesAreFoundWithoutAccentsAndWithTheirSign() throws {
        let person = try JSONDecoder().decode(ChatUser.self, from: Data(#"{"user_id":12,"username":"jnunez","nickname":"José Núñez","type":"human"}"#.utf8))
        let choices = [ChatMentionChoice.person(person, inConversation: true)]
        for query in ["jose", "nunez", "José", "@jose", "@"] { XCTAssertEqual(ChatMentionChoice.matches(choices, query: query).count, 1, query) }
        XCTAssertTrue(ChatNameFormat.matches(person, query: "nunez"))
        XCTAssertTrue("Café".matchesName("cafe")); XCTAssertFalse("Café".matchesName("tea"))
        let users = [ChatSearchEntity(id: 12, label: "José Núñez", aliases: ["jnunez", "José Núñez"], canMention: true)]
        XCTAssertEqual(ChatSearchQuery.suggestions(token: "from:jose", users: users, channels: []).count, 1)
        XCTAssertEqual(try ChatSearchQuery.parse("from:\"jose nunez\"", users: users, channels: []).filters.authorIDs, [12])
        let both = users + [ChatSearchEntity(id: 13, label: "Jose Nunez", aliases: ["Jose Nunez"], canMention: true)]
        XCTAssertEqual(try ChatSearchQuery.parse("from:\"jose nunez\"", users: both, channels: []).filters.authorIDs, [13], "The exact name comes first")
    }

    func testQuotationMarksGroupOnlyAtTheStartOfAWord() throws {
        func keyword(_ text: String) throws -> String { try ChatSearchQuery.parse(text, users: [], channels: []).keyword }
        XCTAssertEqual(try keyword(#"5" pipe has:file"#), #"5" pipe"#)
        XCTAssertEqual(try ChatSearchQuery.parse(#"5" pipe has:file"#, users: [], channels: []).filters.contents, [.file])
        XCTAssertEqual(try keyword(#""two words" 3" x"#), #""two words" 3" x"#)
        XCTAssertEqual(try keyword(#""unfinished phrase"#), #""unfinished phrase"#)
        XCTAssertThrowsError(try keyword(#"from:"Unfinished name"#))
        let text = #"5" fil"#
        XCTAssertEqual(ChatSearchCompletion.trigger(text: text, selection: NSRange(location: text.utf16.count, length: 0))?.prefix, "fil")
    }

    // MARK: Links and languages

    func testLinksEndBeforeAColonAndMayHoldOtherLetters() throws {
        func link(_ text: String) -> String? { ChatMessageFormatting.inline(text).runs.compactMap { $0.link?.absoluteString }.first }
        XCTAssertEqual(link("See https://example.test/a: it works"), "https://example.test/a")
        XCTAssertEqual(ChatMessageLinks.percentEncoded("https://exämple.test/é%20ü?q=ß#ö"), "https://exämple.test/%C3%A9%20%C3%BC?q=%C3%9F#%C3%B6")
        XCTAssertEqual(ChatMessageLinks.percentEncoded("https://example.test"), "https://example.test")
        XCTAssertNotNil(ChatMessageLinks.webURL("https://example.test/é"))
    }

    func testOpenLinkMenuShowsTheAddressBehindALabel() throws {
        let web = NativeInlineLink(label: "https://bank.test", destination: try XCTUnwrap(URL(string: "https://other.test/x")))
        XCTAssertTrue(NativeMessageCommands.openTitle(web).contains("other.test"))
        let person = NativeInlineLink(label: "@Ann", destination: try XCTUnwrap(URL(string: "synology-chat-profile://user/12")))
        XCTAssertEqual(NativeMessageCommands.openTitle(person), "@Ann")
    }

    func testALinkThatShowsAnotherAddressAsksFirst() throws {
        let destination = try XCTUnwrap(URL(string: "https://other.test/login"))
        func disguised(_ label: String) -> Bool { ChatMessageLinks.isDisguised(destination, in: "> See <https://other.test/login|\(label)>") }
        for label in ["https://bank.test/login", "www.bank.test", "Sign in at https://bank.test"] { XCTAssertTrue(disguised(label), label) }
        for label in ["Sign in", "https://other.test", "www.other.test/start"] { XCTAssertFalse(disguised(label), label) }
        XCTAssertFalse(ChatMessageLinks.isDisguised(destination, in: "https://other.test/login | https://bank.test"))
        let model = try model()
        let post = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":9,"channel_id":23,"creator_id":12,"type":"normal","message":"<https://other.test/login|https://bank.test>","create_at":2000,"delete_at":0}"#.utf8))
        model.posts = [post]
        let review = try model.messageLinkIntent(post, destination: destination, source: .body)
        XCTAssertTrue(review.requiresConfirmation); XCTAssertFalse(review.flaggedByServer)
        XCTAssertTrue(ChatMessageLinkPresentation.message(destination, flagged: false).contains(destination.absoluteString))
        XCTAssertNotEqual(ChatMessageLinkPresentation.title(destination, flagged: false), ChatMessageLinkPresentation.title(destination))
    }

    func testEachSnippetLanguageStaysChosen() {
        let aliases = ["django": "html", "rhtml": "html_ruby", "smarty": "smarty", "tex": "latex", "plain_text": "text"]
        for language in NativeSnippetLanguage.all {
            XCTAssertEqual(NativeSnippetLanguage.forFilename(language.filename(from: "Untitled.py")).id, aliases[language.id] ?? language.id, language.title)
        }
    }
}
