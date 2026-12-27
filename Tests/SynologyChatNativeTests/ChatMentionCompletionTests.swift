import XCTest
import AppKit
import SwiftUI
@testable import SynologyChatNative

final class ChatMentionCompletionTests: XCTestCase {
    private func trigger(_ text: String, caret: Int? = nil) -> ChatMentionCompletion.Trigger? {
        ChatMentionCompletion.trigger(text: text, selection: .init(location: caret ?? text.utf16.count, length: 0))
    }
    func testComposerRangeAcceptsExactlyTheCharacterBoundariesInUTF16() {
        let mixed = "A\r\ne\u{301}👩🏿‍💻🇬🇧🇨🇦क्‍ष\u{1100}\u{1161}\u{2028}Z"
        for text in ["", mixed, (NSMutableString(string: mixed).copy() as! NSString) as String] {
            let length = text.utf16.count
            let boundaries = Set((Array(text.indices) + [text.endIndex]).map { $0.utf16Offset(in: text) })
            for start in 0...length {
                for end in start...length {
                    let selection = NSRange(location: start, length: end - start)
                    let actual = ChatComposerEdit.validRange(selection, in: text)
                    if boundaries.contains(start), boundaries.contains(end) {
                        XCTAssertEqual(actual.map { NSRange($0, in: text) }, selection)
                    } else { XCTAssertNil(actual) }
                }
            }
            XCTAssertNil(ChatComposerEdit.validRange(NSRange(location: NSNotFound, length: 1), in: text))
            XCTAssertNil(ChatComposerEdit.validRange(NSRange(location: 1, length: Int.max), in: text))
        }
    }

    func testCompletionLimitsCountUTF16BeforeCaretAndKeepTheWholeReplacementToken() throws {
        for (marker, limit) in [("@", 64), ("#", 32)] {
            let query = String(repeating: "e\u{301}", count: limit / 2)
            let head = marker + query
            let text = head + "x"
            let token = try XCTUnwrap(ChatMentionCompletion.trigger(text: text, selection: NSRange(location: head.utf16.count, length: 0), marker: Character(marker)))
            XCTAssertEqual(token.query.utf8.count, query.utf8.count)
            XCTAssertEqual(token.range, NSRange(location: 0, length: text.utf16.count))
            XCTAssertNil(ChatMentionCompletion.trigger(text: text, selection: NSRange(location: text.utf16.count, length: 0), marker: Character(marker)))
        }
        let name = String(repeating: "aB9_", count: 300)
        let text = "👩🏿‍💻 :" + name + ":"
        for caret in [text.utf16.count - 1, text.utf16.count] {
            let token = try XCTUnwrap(ChatMentionCompletion.trigger(text: text, selection: NSRange(location: caret, length: 0), marker: ":"))
            XCTAssertEqual(token.query, name)
            XCTAssertEqual(token.range, (text as NSString).range(of: ":" + name + ":"))
        }
        let joinedColon = "\u{0600}:ok"
        XCTAssertNil(ChatMentionCompletion.trigger(text: joinedColon, selection: NSRange(location: joinedColon.utf16.count, length: 0), marker: ":"))
    }
    func testEmptyAndPartialMentionAtWordBoundary() throws {
        XCTAssertEqual(trigger("@")?.query, "")
        let value = try XCTUnwrap(trigger("Hello @Pe"))
        XCTAssertEqual(value.query, "Pe"); XCTAssertEqual(value.range, NSRange(location: 6, length: 3))
        XCTAssertEqual(trigger("Hello\n@Pe")?.query, "Pe")
    }
    func testEmailWireURLAndEmbeddedTokensDoNotTrigger() {
        for text in ["me@example", "@@Pe", "https://host/@Pe", "@u:6", "Hello @Pe ", "@Pe!", "word@Pe"] { XCTAssertNil(trigger(text), text) }
        XCTAssertNil(trigger("@u:6", caret: 2))
    }
    func testCodeAndMarkdownLabelsStayLiteral() {
        for text in ["`@Pe", "``@Pe", "```\n@Pe", "```swift\n` @Pe"] { XCTAssertNil(trigger(text), text) }
        // The reader shows square brackets as ordinary text, with the name in them.
        XCTAssertNotNil(trigger("[Hello @Pe"))
        XCTAssertNotNil(trigger("`code` @Pe"))
        XCTAssertNotNil(trigger("``code ` literal`` @Pe"))
        XCTAssertNotNil(trigger("```swift\n`code\n``` @Pe"))
        XCTAssertNotNil(trigger("\\` @Pe"))
    }
    func testNewLineEndsInlineCodeAndLinkLabelsButKeepsFencedCodeLiteral() {
        for ending in ["\n", "\r\n", "\r"] {
            for marker: Character in ["@", "#", ":"] {
                let token = String(marker) + "test"
                func recognizes(_ prefix: String) -> Bool {
                    let text = prefix + token
                    return ChatMentionCompletion.trigger(text: text, selection: NSRange(location: text.utf16.count, length: 0), marker: marker) != nil
                }
                XCTAssertTrue(recognizes("`unfinished" + ending))
                XCTAssertTrue(recognizes("``unfinished" + ending))
                XCTAssertTrue(recognizes("[unfinished" + ending))
                XCTAssertTrue(recognizes("`array[index` "))
                XCTAssertFalse(recognizes("```swift" + ending + "` " + ending))
                XCTAssertTrue(recognizes("```swift" + ending + "[inside" + ending + "``` "))
                XCTAssertTrue(recognizes("[label "))
            }
        }
    }

    func testEmojiDisplayRechecksTheContextOfAnUnchangedShortcode() throws {
        let kind = try XCTUnwrap(ChatReactionKind(rawValue: "rocket"))
        let plain = "Example :rocket:"
        let displayed = NativeComposerTokens.display(plain, attributes: [:])
        let code = "`" + plain
        let quoted = NativeComposerTokens.display(code, attributes: [:], preserving: displayed)
        XCTAssertEqual(quoted.string, code)
        let reopened = NativeComposerTokens.display(plain, attributes: [:], preserving: NSAttributedString(string: code))
        XCTAssertEqual(reopened.string, "Example " + kind.emoji)
        XCTAssertEqual(NativeComposerTokens(reopened).source, plain)
        let dismissed = NSAttributedString(string: plain)
        XCTAssertEqual(NativeComposerTokens.display("New " + plain, attributes: [:], preserving: dismissed).string, "New " + plain)
    }

    func testMentionNamesAndEmojiMapBackToIndependentSourceRanges() throws {
        let name = "Zoë 👩🏽‍💻"
        let source = ":rocket: @u:20 @u:30 @u:100 @u:20x ` @u:20 ` [ @u:20 ]"
        let display = NativeComposerTokens.display(source, attributes: [:], mentionNames: [20: name, 30: name])
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket")).emoji
        XCTAssertEqual(display.string, rocket + " @" + name + " @" + name + " @u:100 @u:20x ` @u:20 ` [ @" + name + " ]")
        let projection = NativeComposerTokens(display)
        XCTAssertEqual(projection.source, source)
        for id in ["@u:20", "@u:30"] {
            let wire = (source as NSString).range(of: id)
            let visible = projection.displayRange(wire)
            XCTAssertEqual((display.string as NSString).substring(with: visible), "@" + name)
            XCTAssertNotNil(display.attribute(.backgroundColor, at: visible.location, effectiveRange: nil))
            XCTAssertEqual(projection.sourceRange(visible), wire)
            XCTAssertFalse(projection.cutsMention(visible))
            XCTAssertTrue(projection.cutsMention(NSRange(location: visible.location + 1, length: 1)))
        }
        let fence = "```\n@u:20\n```\n@u:20"
        XCTAssertEqual(NativeComposerTokens.display(fence, attributes: [:], mentionNames: [20: name]).string,
                       "```\n@u:20\n```\n@" + name)
        let link = "<https://example.test|Ask @u:20 tomorrow>"
        XCTAssertEqual(NativeComposerTokens.display(link, attributes: [:], mentionNames: [20: name]).string, link)
    }

    func testEmojiTriggerRangesAndLiteralContexts() throws {
        func emoji(_ value: String, caret: Int? = nil) -> ChatMentionCompletion.Trigger? {
            ChatMentionCompletion.trigger(text: value, selection: .init(location: caret ?? value.utf16.count, length: 0), marker: ":")
        }
        let prefix = "👩🏽‍💻Hi"
        let token = try XCTUnwrap(emoji(prefix + ":rocket:!", caret: (prefix + ":roc").utf16.count))
        XCTAssertEqual(token.query, "roc")
        XCTAssertEqual(token.range, NSRange(location: prefix.utf16.count, length: 8))
        XCTAssertEqual(emoji(":ROCKET:")?.query, "ROCKET")
        for text in [":", "10:30", "@u:100", "https://host:rock", "[x](https://host:rock", "‘ \u{5c}:rock", "`:rock", "mailto:rock"] {
            XCTAssertNil(emoji(text), text)
        }
    }
    func testInlineEmojiCatalogueUsesVisibleNamesNumericExactMatchesAndBoundedRanking() {
        XCTAssertEqual(ChatReactionKind.inlineSuggestions("rock").map(\.rawValue), ["rocket", "shamrock"])
        XCTAssertEqual(ChatReactionKind.inlineSuggestions("100").map(\.rawValue), ["100"])
        XCTAssertTrue(ChatReactionKind.inlineSuggestions("10").isEmpty)
        XCTAssertEqual(ChatReactionKind.inlineSuggestions("a").count, 20)
        XCTAssertTrue(ChatReactionKind.inlineSuggestions("flag_us").isEmpty)
        XCTAssertNotNil(ChatReactionKind.visibleInlineEmoji(named: "ROCKET"))
    }

    func testSelectionAndInvalidUTF16NeverTrigger() {
        XCTAssertNil(ChatMentionCompletion.trigger(text: "@Pe", selection: .init(location: 1, length: 2)))
        XCTAssertNil(ChatMentionCompletion.trigger(text: "👨‍👩‍👧 @Pe", selection: .init(location: 1, length: 0)))
        XCTAssertNil(trigger("@Pe", caret: NSNotFound))
        XCTAssertNil(trigger("@Pe", caret: -1))
    }
    func testUnicodePrefixAndSuffixArePreserved() throws {
        let source = "👩🏽‍💻 @Пе suffix 🇬🇧"
        let caret = "👩🏽‍💻 @Пе".utf16.count
        let t = try XCTUnwrap(trigger(source, caret: caret))
        let result = try XCTUnwrap(ChatMentionCompletion.insert(userID: 6, trigger: t, text: source, selection: .init(location: caret, length: 0)))
        XCTAssertEqual(result.text, "👩🏽‍💻 @u:6 suffix 🇬🇧")
        XCTAssertEqual(result.selection, NSRange(location: "👩🏽‍💻 @u:6 ".utf16.count, length: 0))
    }
    func testMidTokenCompletionReplacesWholeToken() throws {
        let source = "Hello @Peter tomorrow"
        let caret = "Hello @Pe".utf16.count
        let t = try XCTUnwrap(trigger(source, caret: caret))
        XCTAssertEqual(t.query, "Pe"); XCTAssertEqual(t.range.length, 6)
        let result = ChatMentionCompletion.insert(userID: 6, trigger: t, text: source, selection: .init(location: caret, length: 0))
        XCTAssertEqual(result?.text, "Hello @u:6 tomorrow")
    }
    func testNamePunctuationAtAndBeyondTheCaret() throws {
        for name in ["O'Connor", "D’Arcy", "ops+west", "李'明"] {
            let prefix = "👋🏽 @"
            let source = prefix + name + "! Come along."
            for end in name.indices.dropFirst() + [name.endIndex] {
                let caret = (prefix + name[..<end]).utf16.count
                let token = try XCTUnwrap(trigger(source, caret: caret), source)
                XCTAssertEqual(token.query, String(name[..<end]))
                XCTAssertEqual(token.range, (source as NSString).range(of: "@" + name))
                let edit = ChatMentionCompletion.insert(userID: 20, trigger: token, text: source, selection: NSRange(location: caret, length: 0))
                XCTAssertEqual(edit?.text, "👋🏽 @u:20 ! Come along.")
            }
        }
        for suffix in ["' ", "’ ", "+ "] {
            XCTAssertEqual(trigger("@Alex" + suffix, caret: 5)?.range, NSRange(location: 0, length: 5))
        }
        XCTAssertEqual(trigger("@O'")?.query, "O'")
        XCTAssertEqual(trigger("@ops+ tomorrow", caret: 5)?.query, "ops+")
    }
    func testStaleTriggerAndInvalidIdentityCannotEditDraft() throws {
        let t = try XCTUnwrap(trigger("@Pe"))
        XCTAssertNil(ChatMentionCompletion.insert(userID: 6, trigger: t, text: "@Peter", selection: .init(location: 6, length: 0)))
        XCTAssertNil(ChatMentionCompletion.insert(userID: 0, trigger: t, text: "@Pe", selection: .init(location: 3, length: 0)))
        XCTAssertNil(ChatMentionCompletion.insert(userID: 6, trigger: t, text: "@Pe", selection: .init(location: 2, length: 0)))
    }
    func testQueryBoundAndSeparatorInsertion() throws {
        XCTAssertNotNil(trigger("@" + String(repeating: "a", count: 64)))
        XCTAssertNil(trigger("@" + String(repeating: "a", count: 65)))
        let t = try XCTUnwrap(trigger("@Pe"))
        XCTAssertEqual(ChatMentionCompletion.insert(userID: 6, trigger: t, text: "@Pe", selection: .init(location: 3, length: 0))?.text, "@u:6 ")
    }
}

@MainActor final class NativeMentionCompletionKeyTests: XCTestCase {
    private func event(_ code: UInt16, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: code == 36 ? "\r" : "", charactersIgnoringModifiers: code == 36 ? "\r" : "", isARepeat: false, keyCode: code)!
    }
    #if DEBUG
    func testNarrowingEmojiSuggestionsKeepsTheLastKeyboardChoiceVisible() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let composer = NativeAutocompleteComposer(model: model, channelID: 23, text: .constant(":a"),
            selection: .constant(NSRange(location: 2, length: 0)), focused: .constant(true), label: "Message")
        let host = NSHostingView(rootView: composer.padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 780, height: 370),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(editor.completionShortcut(event(123)))
        await Task.yield()
        window.setContentSize(NSSize(width: 275, height: 370))
        var lastRowVisible = false
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            for list in descendants(host).compactMap({ $0 as? NSScrollView }) where list !== editor.enclosingScrollView {
                guard let document = list.documentView, document.bounds.height > list.documentVisibleRect.height + 60 else { continue }
                let clip = list.documentVisibleRect
                let remaining = document.isFlipped ? document.bounds.maxY - clip.maxY : clip.minY - document.bounds.minY
                if remaining < 3 { lastRowVisible = true; break }
            }
            if lastRowVisible { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(lastRowVisible, "The selected final suggestion scrolled out of view when the labels wrapped")
        XCTAssertTrue(window.firstResponder === editor)
    }

    func testToolbarPickerNavigatesByKeyboardAndRejectsStaleResults() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions: true)
        defer { model.signOutLocally() }
        var inserted: [String] = []
        var focusReturns = 0
        let host = NSHostingView(rootView: NativeMentionPicker(model: model, channelID: 23, restoreFocus: { focusReturns += 1 }) {
            inserted.append($0)
        })
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 320, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap(searchField).first
        }
        host.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(searchField(in: host))
        let delegate = try XCTUnwrap(field.delegate as? NativeEmojiPickerSearchField.Coordinator)
        for _ in 0..<100 where inserted.isEmpty {
            _ = delegate.parent.command(.submit)
            if inserted.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertEqual(inserted, ["@u:10"])
        inserted.removeAll()
        XCTAssertTrue(delegate.parent.command(.down))
        XCTAssertTrue(delegate.parent.command(.down))
        XCTAssertTrue(delegate.parent.command(.submit))
        XCTAssertEqual(inserted, ["@u:20"])
        XCTAssertFalse(delegate.parent.command(.left))
        XCTAssertFalse(delegate.parent.command(.right))
        delegate.parent.text = "here"
        XCTAssertTrue(delegate.parent.command(.submit))
        XCTAssertEqual(inserted.last, "@here")
        inserted.removeAll()
        delegate.parent.text = "no matching person"
        XCTAssertTrue(delegate.parent.command(.submit))
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertTrue(delegate.parent.command(.cancel))
        XCTAssertEqual(focusReturns, 1)
        XCTAssertTrue(inserted.isEmpty)
        delegate.parent.text = "Jordan"
        model.selection = 24
        XCTAssertTrue(delegate.parent.command(.submit))
        XCTAssertTrue(inserted.isEmpty)
    }
    #endif

    func testPlainKeysAreConsumedAndCommandKeysAreLeftAlone() {
        let view = NativeComposerText.ComposerTextView(); view.isEditable = true
        var keys: [NativeComposerCompletionKey] = []
        view.onCompletionKey = { keys.append($0); return true }
        for code: UInt16 in [125,126,116,121,36,48,123,124,53] { view.keyDown(with: event(code)) }
        view.keyDown(with: event(48, flags: .shift))
        XCTAssertEqual(keys, [.next, .previous, .previousPage, .nextPage, .accept, .tab, .left, .right, .dismiss, .backtab])
        XCTAssertTrue(view.string.isEmpty)
        view.keyDown(with: event(36, flags: .command))
        XCTAssertEqual(keys.count, 10)
    }
    func testPageKeysRespectModifiersMarkedTextAndInactiveSuggestions() {
        let view = NativeComposerText.ComposerTextView()
        view.isEditable = true
        var calls = 0
        view.onCompletionKey = { _ in calls += 1; return false }
        for code: UInt16 in [116, 121] {
            XCTAssertFalse(view.completionShortcut(event(code)))
            for flags: NSEvent.ModifierFlags in [.command, .control, .shift, .option] {
                XCTAssertFalse(view.completionShortcut(event(code, flags: flags)))
            }
        }
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertFalse(view.completionShortcut(event(116)))
        XCTAssertFalse(view.completionShortcut(event(121)))
        XCTAssertEqual(calls, 2)
    }
    func testCompletionNavigationLeavesSystemShortcutsAndMarkedTextToAppKit() {
        let view = NativeComposerText.ComposerTextView()
        view.isEditable = true
        var keys: [NativeComposerCompletionKey] = []
        view.onCompletionKey = { keys.append($0); return false }
        XCTAssertFalse(view.completionShortcut(event(48)))
        XCTAssertFalse(view.completionShortcut(event(48, flags: .shift)))
        for code: UInt16 in [48, 123, 124] {
            for flags: NSEvent.ModifierFlags in [.command, .option, .control, [.control, .shift]] {
                XCTAssertFalse(view.completionShortcut(event(code, flags: flags)))
            }
        }
        XCTAssertFalse(view.completionShortcut(event(123, flags: .shift)))
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        for code: UInt16 in [48, 123, 124, 36] { XCTAssertFalse(view.completionShortcut(event(code))) }
        XCTAssertFalse(view.completionShortcut(event(48, flags: .shift)))
        XCTAssertEqual(keys, [.tab, .backtab])
    }
    func testReturnFallsThroughWhenNoSuggestionAcceptsIt() {
        let view = NativeComposerText.ComposerTextView(); view.isEditable = true
        view.onCompletionKey = { _ in false }
        XCTAssertFalse(view.completionShortcut(event(36)))
        view.onCompletionKey = nil
        XCTAssertFalse(view.completionShortcut(event(36)))
    }
}

final class ChatMentionChoiceTests: XCTestCase {
    private func channel(_ type: String, encrypted: Bool = false, joined: Bool = true, closed: Bool = false) throws -> ChatChannel {
        let fields: [String: Any] = ["channel_id": 23, "type": type, "name": "", "encrypted": encrypted,
                                     "unread": 0, "is_joined": joined, "is_closed": closed]
        return try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func user(_ id: Int, _ name: String, _ handle: String, extra: [String: Any] = [:]) throws -> ChatUser {
        let fields: [String: Any] = ["user_id": id, "username": handle, "nickname": name, "type": "human", "human_type": "dsm"]
        return try JSONDecoder().decode(ChatUser.self, from: JSONSerialization.data(withJSONObject: fields.merging(extra) { _, new in new }))
    }

    func testPastedNamesNeedOneExactEligibleAccount() throws {
        let users = try [user(6, "ΑΛΕΞΟΣ", "ops+west"), user(7, "Ops+West", "second"),
                         user(8, "DUP", "dup"), user(12, "Visitor", "visit", extra: ["human_type": "guest"]),
                         user(13, "gone", "disabled", extra: ["is_disabled": true]),
                         user(14, "robot", "bot", extra: ["type": "bot"]),
                         user(15, "Legacy", "legacy", extra: ["human_type": NSNull()]),
                         user(16, "Here", "human-here"), user(17, "Accent", "café"),
                         user(18, "Another", "cafe\u{301}")]
        let index = ChatExactMentions(users)
        func resolve(_ text: String, in room: ChatChannel, members: Set<Int64> = [6, 8]) -> String {
            index.resolve(in: text, contextRange: NSRange(location: 0, length: text.utf16.count),
                          caret: text.utf16.count, channel: room, memberIDs: members)?.text ?? text
        }
        let room = try channel("private")
        XCTAssertEqual(resolve("@αλεξος @OPS+WEST @Dup @visIT @visi @disabled @bot @legacy @HERE @CHANNEL", in: room),
                       "@u:6 @OPS+WEST @u:8 @u:12 @visi @disabled @bot @legacy @HERE @channel")
        XCTAssertEqual(resolve("@Café @Cafe\u{301}", in: room), "@u:17 @u:18")
        XCTAssertEqual(resolve("@legacy @HERE", in: try channel("anonymous"), members: [15, 16]), "@u:15 @u:16")
        XCTAssertEqual(resolve("@DUP @u:6 @HERE @CHANNEL", in: try channel("private", encrypted: true)),
                       "@dup @ops+west @human-here @CHANNEL")
        XCTAssertEqual(resolve("@DUP @CHANNEL", in: try channel("private", closed: true)), "@DUP @CHANNEL")
        let literal = "@DUP! https://example.test/@DUP me@DUP @DUP# @DUP/name x\t@DUP"
        XCTAssertEqual(resolve(literal, in: room), literal)
    }

    func testEncryptedHighlightRequiresOneEligibleAccountAndKeepsWireSpelling() throws {
        let index = ChatExactMentions(try [user(7, "Ops", "Night Shift"), user(8, "Twin", "east"),
                                           user(9, "Twin", "west"), user(10, "here", "day shift")])
        let encrypted = try channel("private", encrypted: true), group = try channel("private")
        func labels(_ source: String, _ room: ChatChannel, joinedWords: Bool = false) -> [String] {
            index.literalHighlights(in: source, channel: room, memberIDs: [7, 8]) { _, _ in joinedWords }
                .map { (source as NSString).substring(with: $0) }
        }
        let draft = "@OPS @u:7 @Twin @HERE @CHANNEL @Night Shift ` @ops ` [ @OPS ] <https://example.test| @ops >"
        XCTAssertEqual(labels(draft, encrypted), ["@OPS", "@u:7", "@HERE", "@OPS"])
        XCTAssertEqual(labels(draft, encrypted, joinedWords: true), ["@OPS", "@u:7", "@HERE", "@Night Shift", "@OPS"])
        XCTAssertEqual(labels(draft, group), ["@CHANNEL"])
        XCTAssertEqual(labels("@channel @here", try channel("anonymous")), [])
        XCTAssertEqual(labels("@Ops", try channel("private", encrypted: true, closed: true)), [])
        XCTAssertEqual(labels("@Night Shifted @unknown @Ops,", encrypted, joinedWords: true), [])
        let pasted = "@Ops @u:7 @Night Shift"
        let resolved = try XCTUnwrap(index.resolve(in: pasted, contextRange: NSRange(location: 0, length: pasted.utf16.count),
                                                   caret: pasted.utf16.count, channel: encrypted, memberIDs: [7]))
        XCTAssertEqual(resolved.text, "@Night Shift @Night Shift @Night Shift")
        XCTAssertEqual(resolved.multiwordRanges, [NSRange(location: 0, length: 12), NSRange(location: 13, length: 12)])
    }

    @MainActor func testEncryptedHighlightKeepsEditableOffsetsAndUndoAcrossMultiwordPaste() async throws {
        _ = NSApplication.shared
        let index = ChatExactMentions(try [user(7, "Ops", "Night Shift")])
        let room = try channel("private", encrypted: true)
        let field = NativeComposerText(text: .constant("Ask "), selection: .constant(NSRange(location: 4, length: 0)),
                                       focused: .constant(false), label: "Message",
                                       literalHighlights: { source, allowsMultiword in
            index.literalHighlights(in: source, channel: room, memberIDs: [7], allowsMultiword: allowsMultiword)
        }, resolvePastedMentions: { source, range, caret in
            index.resolve(in: source, contextRange: range, caret: caret, channel: room, memberIDs: [7])
        }, editorTarget: .init())
        let coordinator = field.makeCoordinator(), scroll = field.makeComposerView(coordinator: coordinator)
        defer { withExtendedLifetime(coordinator) {} }
        let editor = try XCTUnwrap(scroll.documentView as? NativeComposerText.ComposerTextView)
        func highlight(_ offset: Int) -> Bool {
            editor.textStorage?.attribute(.backgroundColor, at: offset, effectiveRange: nil) != nil
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("@OPS", forType: .string)
        editor.setSelectedRange(NSRange(location: 4, length: 0))
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        XCTAssertEqual(editor.string, "Ask @Night Shift")
        XCTAssertTrue(highlight(4))
        XCTAssertTrue(highlight(15))
        let inside = NSRange(location: 11, length: 1)
        XCTAssertEqual(editor.emojiProjection?.sourceRange(inside), inside)
        editor.setSelectedRange(inside)
        editor.breakUndoCoalescing()
        try await Task.sleep(nanoseconds: 40_000_000)
        editor.insertText("X", replacementRange: inside)
        XCTAssertEqual(editor.emojiProjection?.source, "Ask @Night Xhift")
        XCTAssertFalse(highlight(4))
        XCTAssertFalse(highlight(15))
        try await Task.sleep(nanoseconds: 40_000_000)
        editor.undo(nil)
        XCTAssertEqual(editor.emojiProjection?.source, "Ask @Night Shift")
        XCTAssertTrue(highlight(15))
        editor.redo(nil)
        XCTAssertEqual(editor.emojiProjection?.source, "Ask @Night Xhift")
        XCTAssertFalse(highlight(15))
    }

    func testTypedAliasSurvivesAnUnrelatedEditAndCanBeReplacedByPaste() throws {
        let source = "Ask @OnCall today"
        let original = NSAttributedString(string: source)
        let names: [Int64: String] = [20: "ops+west"]
        let range = (source as NSString).range(of: "@OnCall")
        let typed = try XCTUnwrap(NativeComposerTokens(original).markingTypedMentions(
            [.init(range: range, wire: "@u:20")], in: original, names: names))
        let edit = "Please ask @u:20 today"
        let moved = NativeComposerTokens.display(edit, attributes: [:], preserving: typed, mentionNames: names)
        XCTAssertEqual(moved.string, "Please ask @OnCall today")
        XCTAssertEqual(NativeComposerTokens(moved).source, edit)
        let pasted = NativeComposerTokens.display("Ask @u:20 today", attributes: [:], preserving: typed,
                                                 excludingMentionSelection: range, mentionNames: names)
        XCTAssertEqual(pasted.string, "Ask @ops+west today")
    }

    func testTypedMentionUsesTheWordAtTheCaretAndTheCurrentRoom() throws {
        let index = ChatExactMentions(try [user(6, "Ann", "ops"), user(7, "Anna", "ops+west"),
                                           user(8, "Twin", "first"), user(9, "Twin", "second")])
        let room = try channel("private"), encrypted = try channel("private", encrypted: true)
        func ids(_ source: String, _ caret: Int, in channel: ChatChannel) -> [String] {
            index.typed(in: source, at: caret, channel: channel, memberIDs: [6, 7]).map(\.wire)
        }
        XCTAssertEqual(ids("@Ann", 4, in: room), ["@u:6"])
        XCTAssertEqual(ids("@Anna", 4, in: room), ["@u:7"])
        XCTAssertEqual(ids("@ops+west @Twin @other", 5, in: room), ["@u:7"])
        XCTAssertEqual(ids("@Ann @Anna", 5, in: room), ["@u:6", "@u:7"])
        XCTAssertEqual(ids("text @Ann", 1, in: room), [])
        XCTAssertEqual(ids("text @Ann ", 1, in: room), ["@u:6"])
        XCTAssertEqual(ids("@Twin", 5, in: room), [])
        XCTAssertEqual(ids("@Ann", 4, in: encrypted), [])
        XCTAssertEqual(ids("code ` @Ann `", 10, in: room), [])
        XCTAssertEqual(ids("[ @Ann ]", 6, in: room), ["@u:6"])
        XCTAssertEqual(ids("mail@Ann", 8, in: room), [])
    }

    @MainActor func testPastingUsesTheCurrentAccountDirectoryAfterAnAliasChanges() throws {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
        model.connected = true
        model.channels = [try channel("private")]
        model.selection = 23
        let alias = "@oncall"
        let range = NSRange(location: 0, length: alias.utf16.count)
        func resolve() -> String? {
            model.resolvePastedMentions(in: alias, range: range, caret: range.length, channelID: 23)?.text
        }
        model.directory = [try user(6, "OnCall", "first")]
        XCTAssertEqual(resolve(), "@u:6")
        model.handleLiveEvent(.init(name: "client.user.update", payload: .object(["user_id": .integer(6)])))
        XCTAssertNil(resolve())
        model.directory = [try user(6, "Retired", "first"), try user(7, "Oncall", "second")]
        XCTAssertEqual(resolve(), "@u:7")
        model.signOutLocally()
        XCTAssertNil(resolve())
    }

    func testGreekMentionsMatchWordFinalSigmaInNicknameAndUsername() throws {
        let member = try user(6, "ΝΙΚΟΣ", "member")
        let guest = try user(7, "Visitor", "ΝΙΚΟΣ.2")
        let choices = ChatMentionChoice.choices(in: try channel("private"), memberIDs: [6, 10], users: [member, guest])
        XCTAssertEqual(ChatMentionChoice.matches(choices, query: "νκος").map(\.id), ["@u:6", "@u:7"])
        XCTAssertTrue(ChatMentionChoice.matches(choices, query: "νκοσ").isEmpty)
    }

    func testGroupMentionsUseConversationTypeAndFullMembership() throws {
        let member = try user(6, "Here", "here")
        func choices(_ room: ChatChannel, _ ids: Set<Int64> = [6, 10]) -> [String] {
            ChatMentionChoice.choices(in: room, memberIDs: ids, users: [member]).map(\.id)
        }
        for type in ["private", "public"] {
            XCTAssertEqual(choices(try channel(type)), ["@u:6", "@channel", "@here"])
        }
        XCTAssertEqual(choices(try channel("anonymous"), [6, 10, 17]), ["@u:6", "@channel", "@here"])
        for room in try [channel("anonymous"), channel("chatbot"), channel("private", encrypted: true)] {
            XCTAssertEqual(choices(room), ["@u:6"])
        }
        XCTAssertEqual(choices(try channel("private", closed: true)), [])
        XCTAssertEqual(choices(try channel("private", joined: false)), [])
    }

    func testDirectoryIncludesGuestsAndSeparatesOutsidersFromEligibleMembers() throws {
        let users = try [user(1, "Guest", "guest_a", extra: ["human_type": "guest"]),
                         user(2, "Bot", "", extra: ["type": "bot"]), user(3, "Outside", "outside"),
                         user(4, "Disabled", "disabled", extra: ["is_disabled": true]),
                         user(5, "Deleted", "deleted", extra: ["delete_at": 1]), user(6, "", ""),
                         user(7, "Removed", "gone", extra: ["deleted": true])]
        let room = try channel("private", encrypted: true)
        let choices = ChatMentionChoice.choices(in: room, memberIDs: [1, 2, 4, 5, 6], users: users)
        XCTAssertEqual(choices.map(\.id), ["@u:1", "@u:3"])
        XCTAssertEqual(choices.filter(\.outsideConversation).map(\.id), ["@u:3"])
    }

    func testDuplicateNamesAreDistinguishableInBothDisplayModesAndRankedByHandle() throws {
        let users = try [user(20, "Jordan Lee", "work"), user(30, "Jordan Lee", "home"), user(10, "Friend", "jrd")]
        let choices = ChatMentionChoice.choices(in: try channel("public"), memberIDs: [10, 20, 30], users: users)
        XCTAssertEqual(ChatMentionChoice.matches(choices, query: "JrD").map(\.id), ["@u:10", "@u:30", "@u:20"])
        XCTAssertEqual(ChatMentionChoice.matches(choices, query: "hme").map(\.id), ["@u:30"])
        XCTAssertEqual(ChatMentionChoice.matches(choices, query: "hr").map(\.id), ["@here"])
        XCTAssertEqual(ChatMentionChoice.matches(choices, query: "chn").map(\.id), ["@channel"])
        XCTAssertEqual(ChatMentionChoice.person(users[0], inConversation: true).accessibilityLabel(format: .nickname), "Mention Jordan Lee, @work")
        XCTAssertEqual(ChatMentionChoice.person(users[1], inConversation: true).accessibilityLabel(format: .nickname), "Mention Jordan Lee, @home")
        XCTAssertEqual(ChatMentionChoice.person(users[0], inConversation: true).accessibilityLabel(format: .username), "Mention work, Jordan Lee")
    }

    func testDirectoryRankingRespectsMembershipThenMatchThenPresence() throws {
        let users = try [user(1, "Jordan", "zebra", extra: ["status": "online"]),
                         user(2, "Jordan", "alpha", extra: ["status": "offline"]),
                         user(3, "Jordan", "third", extra: ["status": "online"])]
        for room in try [channel("private"), channel("anonymous"), channel("private", encrypted: true)] {
            let choices = ChatMentionChoice.choices(in: room, memberIDs: [1, 2], users: users)
            let matches = ChatMentionChoice.matches(choices, query: "jrd")
            XCTAssertEqual(matches.map(\.id), ["@u:1", "@u:2", "@u:3"])
            let outside = try XCTUnwrap(matches.last)
            XCTAssertEqual(outside.text(encrypted: room.encrypted), room.encrypted ? "@third" : "@u:3")
            XCTAssertEqual(outside.accessibilityLabel(format: .nickname), "Mention Jordan, @third, Outside this conversation")
        }
    }

    @MainActor func testOpenPeopleCatalogueInvalidatesForRelevantEventsWithoutRestartingHashtags() throws {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
        model.connected = true
        model.channels = [try channel("private")]
        model.selection = 23
        func scope(_ people: Bool) throws -> NativeChatPreviewModel.MentionScope {
            try XCTUnwrap(model.mentionScope(channelID: 23, rootID: nil, includesPeople: people))
        }
        let before = try scope(true)
        let hashtags = try scope(false)
        for (name, channel) in [("client.channel.join", 24), ("client.channel.typing_v2", 23)] {
            model.handleLiveEvent(.init(name: name, payload: .object(["channel_id": .integer(Int64(channel))])))
            XCTAssertEqual(try scope(true), before)
        }
        model.handleLiveEvent(.init(name: "client.broadcast", payload: .object([
            "type": .string("channel.join"), "data": .object(["channel_id": .integer(23)])
        ])))
        let changedMembership = try scope(true)
        XCTAssertNotEqual(changedMembership, before)
        model.handleLiveEvent(.init(name: "client.user.update", payload: .object(["user_id": .integer(20)])))
        XCTAssertNotEqual(try scope(true), changedMembership)
        XCTAssertEqual(try scope(false), hashtags)
    }

    func testEncryptedAndGroupInsertionsPreserveSurroundingDraftAndCaret() throws {
        let draft = "👩🏽‍💻 @hr suffix"
        let caret = NSRange(location: "👩🏽‍💻 @hr".utf16.count, length: 0)
        let trigger = try XCTUnwrap(ChatMentionCompletion.trigger(text: draft, selection: caret))
        let member = ChatMentionChoice.person(try user(6, "Peter", "sample person"), inConversation: true)
        for (choice, encrypted, expected) in [(member, false, "@u:6"), (member, true, "@sample person"), (.here, false, "@here"), (.channel, false, "@channel")] {
            let edit = try XCTUnwrap(ChatMentionCompletion.insert(choice, encrypted: encrypted, trigger: trigger, text: draft, selection: caret))
            XCTAssertEqual(edit.text, "👩🏽‍💻 " + expected + " suffix")
            XCTAssertEqual(edit.selection.location, ("👩🏽‍💻 " + expected + " ").utf16.count)
            XCTAssertNil(ChatMentionCompletion.insert(choice, encrypted: encrypted, trigger: trigger, text: "changed", selection: caret))
        }
    }
}
