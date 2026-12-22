import XCTest
import AppKit
import SwiftUI
@testable import SynologyChatNative

final class ChatComposerFormattingTests: XCTestCase {
    @MainActor func testFormattingGuideExposesAndCopiesEveryExample() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let guide = NativeFormattingGuide(pasteboard: board).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: guide)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 570, height: 500),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func button(_ label: String) -> AnyObject? {
            var pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityRole?() == .button, item.accessibilityLabel?() == label { return item }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            if button("Copy Bold example") != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let examples = [
            ("Bold", "*Important*"), ("Italic", "_In progress_"), ("Strikethrough", "~Postponed~"),
            ("Bulleted list", "* Tea\n* Coffee"), ("Quote", "> A reply"), ("Multiline quote", ">>>First line\nSecond line"),
            ("Inline code", "`status`"), ("Code block", "```\nlet ready = true\n```"),
            ("Labelled link", "<https://example.com|Website>")
        ]
        for (name, expected) in examples {
            let action = try XCTUnwrap(button("Copy " + name + " example"), name)
            XCTAssertEqual(action.accessibilityPerformPress?(), true, name)
            XCTAssertEqual(board.string(forType: .string), expected, name)
        }
    }

    func testSelectionAroundCodeAndLabelledLinksTogglesEligibleWordsTogether() throws {
        let code = "`研究😀`", link = "<https://example.test/file|Open `file`>"
        let text = "Open " + code + " and " + link + " now"
        let all = NSRange(location: 0, length: text.utf16.count)
        for style in [ChatComposerEdit.Style.bold, .italic, .strike] {
            let marker = try XCTUnwrap(style.marker)
            let result = ChatComposerEdit.format(style, text: text, selection: all)
            let expected = ["Open", "and", "now"].map { marker + $0 + marker }
            XCTAssertEqual(result.text, [expected[0], code, expected[1], link, expected[2]].joined(separator: " "))
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: result.text, selection: result.selection), [style])
            let removed = ChatComposerEdit.format(style, text: result.text, selection: result.selection)
            XCTAssertEqual(removed.text, text)
            XCTAssertEqual(removed.selection, all)
        }
    }

    func testEmphasisLeavesTokenInteriorsAndAdjacentTextIntact() {
        for token in ["`研究😀`", "<https://example.test|資料😀>"] {
            let text = token + "tail"
            let all = NSRange(location: 0, length: text.utf16.count)
            let applied = ChatComposerEdit.format(.bold, text: text, selection: all)
            XCTAssertEqual(applied.text, token + "*tail*")
            let removed = ChatComposerEdit.format(.bold, text: applied.text, selection: applied.selection)
            XCTAssertEqual(removed.text, text)
            XCTAssertEqual(removed.selection, all)
            let inner = (text as NSString).range(of: "😀")
            let unchanged = ChatComposerEdit.format(.bold, text: text, selection: inner)
            XCTAssertEqual(unchanged.text, text)
            XCTAssertEqual(unchanged.selection, inner)
            XCTAssertFalse(ChatComposerFormatContext.activeStyles(text: text, selection: inner).contains(.bold))
        }
    }

    func testFormattingAroundTagsMentionsAndEmojiKeepsTheirSourceIntact() throws {
        let source = "Ask @u:6 about #資料 :thumbsup_tone3: today 😀"
        let all = NSRange(location: 0, length: source.utf16.count)
        for style in [ChatComposerEdit.Style.bold, .italic, .strike] {
            let marker = try XCTUnwrap(style.marker)
            let applied = ChatComposerEdit.format(style, text: source, selection: all)
            XCTAssertEqual(applied.text, marker + "Ask" + marker + " @u:6 " + marker + "about" + marker + " #資料 :thumbsup_tone3: " + marker + "today 😀" + marker)
            let rendered = ChatMessageFormatting.inline(applied.text, mentions: [6:"Café"])
            XCTAssertEqual(String(rendered.characters), "Ask @Café about #資料 👍🏽 today 😀")
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: applied.text, selection: applied.selection), [style])
            let removed = ChatComposerEdit.format(style, text: applied.text, selection: applied.selection)
            XCTAssertEqual(removed.text, source)
            XCTAssertEqual(removed.selection, all)
        }
    }

    func testEmphasisAroundBareURLsKeepsOriginalDestinationAndSelection() {
        let url = "https://example.test/file?word=検索"
        let source = "Open " + url + " now 😀"
        let all = NSRange(location: 0, length: source.utf16.count)
        for style in [ChatComposerEdit.Style.bold, .italic, .strike] {
            let marker = style.marker!
            let applied = ChatComposerEdit.format(style, text: source, selection: all)
            XCTAssertEqual(applied.text, marker + "Open" + marker + " " + url + " " + marker + "now 😀" + marker)
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: applied.text, selection: applied.selection), [style])
            let rendered = ChatMessageFormatting.inline(applied.text)
            XCTAssertEqual(String(rendered.characters), source)
            XCTAssertEqual(NativeInlineLink.links(in: rendered).map(\.label), [url])
            let removed = ChatComposerEdit.format(style, text: applied.text, selection: applied.selection)
            XCTAssertEqual(removed.text, source)
            XCTAssertEqual(removed.selection, all)
        }
    }

    func testMixedMultilineInlineStylesApplyToUnstyledTextAndRemoveTogether() throws {
        for style in [ChatComposerEdit.Style.bold, .italic, .strike, .code] {
            let marker = try XCTUnwrap(style.marker)
            let marked = marker + "Café 👩‍💻" + marker
            let original = marked + "\r\n  \rPlain " + marker + "already" + marker + " tail\nOutside"
            let selection = (original as NSString).range(of: "👩‍💻" + marker + "\r\n  \rPlain " + marker + "already" + marker + " tail")
            let expected = marked + "\r\n  \r" + marker + "Plain" + marker + " " + marker + "already" + marker + " " + marker + "tail" + marker + "\nOutside"
            let applied = ChatComposerEdit.format(style, text: original, selection: selection)
            XCTAssertEqual(applied.text, expected, style.label)
            XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: applied.text, selection: applied.selection).contains(style))
            XCTAssertTrue((applied.text as NSString).substring(with: applied.selection).hasPrefix("👩‍💻"))
            let removed = ChatComposerEdit.format(style, text: applied.text, selection: applied.selection)
            XCTAssertEqual(removed.text, "Café 👩‍💻\r\n  \rPlain already tail\nOutside")
            XCTAssertEqual((removed.text as NSString).substring(with: removed.selection), "👩‍💻\r\n  \rPlain already tail")
        }
    }

    func testMultilineFormattingPreservesNestedStylesLiteralCodeAndLinePrefixes() {
        let text = "* *one*\n> _two_\n`literal`\n```\n* source\n```"
        let all = NSRange(location: 0, length: text.utf16.count)
        let applied = ChatComposerEdit.format(.bold, text: text, selection: all)
        XCTAssertEqual(applied.text, "* *one*\n> _*two*_\n`literal`\n```\n* source\n```")
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: applied.text, selection: applied.selection).contains(.bold))
        let removed = ChatComposerEdit.format(.bold, text: applied.text, selection: applied.selection)
        XCTAssertEqual(removed.text, "* one\n> _two_\n`literal`\n```\n* source\n```")
        XCTAssertEqual(removed.selection, NSRange(location: 0, length: removed.text.utf16.count))
    }

    func testFormattingCompactQuotesUsesOnlyStructuralPrefixesAndRoundTrips() {
        let original = ">First\r\n>>>Second\n>>>Third"
        let all = NSRange(location: 0, length: original.utf16.count)
        let applied = ChatComposerEdit.format(.bold, text: original, selection: all)
        // The second >>> occurs inside the multiline quote and introduces an
        // ordinary quote whose text starts with two literal greater-than signs.
        XCTAssertEqual(applied.text, ">*First*\r\n>>>*Second*\n>*>>Third*")
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: applied.text, selection: applied.selection).contains(.bold))
        let removed = ChatComposerEdit.format(.bold, text: applied.text, selection: applied.selection)
        XCTAssertEqual(removed.text, original)
        XCTAssertEqual(removed.selection, all)
    }

    func testMultilineSelectionInsideDistinctStylePairsRemovesBothPairs() {
        let text = "*First*\r\n*Second*"
        let selection = (text as NSString).range(of: "First*\r\n*Second")
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: text, selection: selection).contains(.bold))
        let removed = ChatComposerEdit.format(.bold, text: text, selection: selection)
        XCTAssertEqual(removed.text, "First\r\nSecond")
        XCTAssertEqual(removed.selection, NSRange(location: 0, length: removed.text.utf16.count))
    }

    func testMixedListAndQuoteSelectionsApplyOnlyMissingPrefixesAndMapTheirEndpoints() {
        for (style, marker) in [(ChatComposerEdit.Style.bullet, "* "), (.quote, "> ")] {
            let original = marker + "Café 👩‍💻\r\nplain\r" + marker + "last\nOutside"
            let selection = (original as NSString).range(of: "👩‍💻\r\nplain\r" + marker + "la")
            XCTAssertFalse(ChatComposerFormatContext.activeStyles(text: original, selection: selection).contains(style))
            let applied = ChatComposerEdit.format(style, text: original, selection: selection)
            XCTAssertEqual(applied.text, marker + "Café 👩‍💻\r\n" + marker + "plain\r" + marker + "last\nOutside")
            XCTAssertEqual((applied.text as NSString).substring(with: applied.selection),
                           "👩‍💻\r\n" + marker + "plain\r" + marker + "la")
            XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: applied.text, selection: applied.selection).contains(style))
            let removed = ChatComposerEdit.format(style, text: applied.text, selection: applied.selection)
            XCTAssertEqual(removed.text, "Café 👩‍💻\r\nplain\rlast\nOutside")
            XCTAssertEqual((removed.text as NSString).substring(with: removed.selection), "👩‍💻\r\nplain\rla")
        }
    }

    func testCompactQuoteUsesTheSamePrefixInReaderToolbarAndSelectionMapping() {
        let source = ">café\r\n> 👩‍💻 details"
        let selection = (source as NSString).range(of: "fé\r\n> 👩‍💻")
        XCTAssertEqual(ChatMessageFormatting.blocks(source).map(\.kind), [.quote, .quote])
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: source, selection: selection).contains(.quote))
        let plain = ChatComposerEdit.format(.quote, text: source, selection: selection)
        XCTAssertEqual(plain.text, "café\r\n👩‍💻 details")
        XCTAssertEqual((plain.text as NSString).substring(with: plain.selection), "fé\r\n👩‍💻")
        let mixed = ">compact\nPlain\n> spaced"
        let all = NSRange(location: 0, length: mixed.utf16.count)
        XCTAssertEqual(ChatComposerEdit.format(.quote, text: mixed, selection: all).text,
                       ">compact\n> Plain\n> spaced")
    }

    func testMixedLineEndingsRetainBytesAndUTF16SelectionWhenTogglingStyles() {
        let source = "Résumé 👩‍💻\r\nsecond\rthird\nlast"
        let whole = NSRange(location: 0, length: source.utf16.count)
        let bold = ChatComposerEdit.format(.bold, text: source, selection: whole)
        XCTAssertEqual(bold.text, "*Résumé 👩‍💻*\r\n*second*\r*third*\n*last*")
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: bold.text, selection: bold.selection).contains(.bold))
        XCTAssertEqual(ChatComposerEdit.format(.bold, text: bold.text, selection: bold.selection).text, source)

        let selected = (source as NSString).range(of: "👩‍💻\r\nsecond\rth")
        for (style, marker) in [(ChatComposerEdit.Style.quote, "> "), (.bullet, "* ")] {
            let applied = ChatComposerEdit.format(style, text: source, selection: selected)
            XCTAssertEqual(applied.text, marker + "Résumé 👩‍💻\r\n" + marker + "second\r" + marker + "third\nlast")
            XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: applied.text, selection: applied.selection).contains(style))
            let removed = ChatComposerEdit.format(style, text: applied.text, selection: applied.selection)
            XCTAssertEqual(removed.text, source)
            XCTAssertEqual(removed.selection, selected)
        }
    }

    func testFencedWindowsCodeRemovesOnlyFenceLinesAroundUnicodeSelection() {
        let source = "Intro\r\n```\r\n👩‍💻 first\r\nsecond\r\n```\r\nTail"
        let selected = (source as NSString).range(of: "👩‍💻 first\r\nsecond")
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: source, selection: selected), [.codeBlock])
        let removed = ChatComposerEdit.format(.codeBlock, text: source, selection: selected)
        XCTAssertEqual(removed.text, "Intro\r\n👩‍💻 first\r\nsecond\r\nTail")
        XCTAssertEqual((removed.text as NSString).substring(with: removed.selection), "👩‍💻 first\r\nsecond")
        let restored = ChatComposerEdit.format(.codeBlock, text: removed.text, selection: removed.selection)
        XCTAssertEqual(restored.text, source)
        XCTAssertEqual(restored.selection, selected)
    }

    func testToolbarUsesOriginalUTF16RangesForCodeAndSurroundingEmphasis() {
        for (marker, style) in [("*", ChatComposerEdit.Style.bold), ("_", .italic), ("~", .strike)] {
            let inner = "👩‍💻用"
            let crossed = "前 " + marker + "open `" + inner + "` now" + marker
            let target = (crossed as NSString).range(of: inner)
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: crossed, selection: target), [.code])
            let removed = ChatComposerEdit.format(.code, text: crossed, selection: target)
            XCTAssertEqual(removed.text, "前 " + marker + "open " + inner + " now" + marker)
            XCTAssertEqual((removed.text as NSString).substring(with: removed.selection), inner)
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: removed.text, selection: removed.selection), [style])

            let adjacent = marker + "`" + inner + "`" + marker
            let range = (adjacent as NSString).range(of: inner)
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: adjacent, selection: range), [style])
        }
        let link = "*see <https://example.test|File `name`> now*"
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text: link, selection: (link as NSString).range(of: "name")).isEmpty)
    }

    func testNetworkPathStyleKeepsWireTextAndRejectsAnEscapedClosingMarker() {
        let path = #"\\server\研究\café"#
        let selected = (path as NSString).range(of: path)
        for (style, mark) in [(ChatComposerEdit.Style.bold, "*"), (.italic, "_")] {
            let formatted = ChatComposerEdit.format(style, text: path, selection: selected)
            XCTAssertEqual(formatted.text, mark + path + mark)
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: formatted.text, selection: formatted.selection), [style])
            let restored = ChatComposerEdit.format(style, text: formatted.text, selection: formatted.selection)
            XCTAssertEqual(restored.text, path)
            XCTAssertEqual(restored.selection, selected)
            let unfinished = mark + path + "\\" + mark
            XCTAssertFalse(ChatComposerFormatContext.activeStyles(text: unfinished,
                selection: (unfinished as NSString).range(of: "研究")).contains(style))
        }
    }

    func testEscapedDelimitersKeepToolbarOnTheOriginalUTF16Selection() {
        for (source, style, plain) in [
            (#"`emoji \`👩‍💻\` suffix`"#, ChatComposerEdit.Style.code, #"emoji \`👩‍💻\` suffix"#),
            (#"~emoji \~👩‍💻 suffix~"#, .strike, #"emoji \~👩‍💻 suffix"#),
            ("```\n" + #"example \``` 👩‍💻 suffix"# + "\n```", .codeBlock, #"example \``` 👩‍💻 suffix"#)
        ] {
            for selectedText in ["👩‍💻", "suffix"] {
                let selection = (source as NSString).range(of: selectedText)
                XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: source, selection: selection), [style])
                let edit = ChatComposerEdit.format(style, text: source, selection: selection)
                XCTAssertEqual(edit.text, plain)
                XCTAssertEqual((edit.text as NSString).substring(with: edit.selection), selectedText)
            }
        }
        let body = #"example \``` 👩‍💻 suffix"#
        let edit = ChatComposerEdit.format(.codeBlock, text: body, selection: NSRange(location: 0, length: body.utf16.count))
        XCTAssertEqual(edit.text, "```\n" + body + "\n```")
        XCTAssertEqual((edit.text as NSString).substring(with: edit.selection), body)
    }

    func testCaretAndPartialUnicodeSelectionRemoveEnclosingStyleWithoutLosingSelection() {
        let source = "Before *café 👀 tomorrow* after"
        let selected = (source as NSString).range(of:"👀")
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:source,selection:selected),[.bold])
        let removed = ChatComposerEdit.format(.bold,text:source,selection:selected)
        XCTAssertEqual(removed.text,"Before café 👀 tomorrow after")
        XCTAssertEqual((removed.text as NSString).substring(with:removed.selection),"👀")
        let caret = NSRange(location:(source as NSString).range(of:"tomorrow").location+2,length:0)
        let plain = ChatComposerEdit.format(.bold,text:source,selection:caret)
        XCTAssertEqual(plain.text,removed.text)
        XCTAssertEqual(plain.selection.location,caret.location-1)
        XCTAssertEqual(plain.selection.length,0)
        XCTAssertTrue(ChatMessageFormatting.inline(plain.text).runs.allSatisfy { $0.inlinePresentationIntent == nil })
    }
    func testNestedStyleRemovalAndSelectedDelimitersKeepOtherStyles() {
        let text = "_*café 👀*_"
        let selection = (text as NSString).range(of:"café 👀")
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:text,selection:selection),[.bold,.italic])
        let bold = ChatComposerEdit.format(.bold,text:text,selection:selection)
        XCTAssertEqual(bold.text,"_café 👀_")
        XCTAssertEqual((bold.text as NSString).substring(with:bold.selection),"café 👀")
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:bold.text,selection:bold.selection),[.italic])
        let whole = ChatComposerEdit.format(.italic,text:bold.text,selection:NSRange(location:0,length:bold.text.utf16.count))
        XCTAssertEqual(whole.text,"café 👀")
        XCTAssertEqual(whole.selection,NSRange(location:0,length:whole.text.utf16.count))
    }
    func testFormattingContextMatchesLiteralCodeEscapesAndWhitespaceBoundaries() {
        for text in [#"\*literal*"#,"word*literal*","* literal*","*literal *"] {
            let selection = (text as NSString).range(of:"literal")
            XCTAssertFalse(ChatComposerFormatContext.activeStyles(text:text,selection:selection).contains(.bold),text)
            XCTAssertFalse(ChatMessageFormatting.inline(text).runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true },text)
        }
        let inline = "`*literal*`"
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:inline,selection:(inline as NSString).range(of:"literal")),[.code])
        let fenced = "```\n* literal\n> code\n```"
        let selected = (fenced as NSString).range(of:"literal")
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:fenced,selection:selected),[.codeBlock])
        let removed = ChatComposerEdit.format(.codeBlock,text:fenced,selection:selected)
        XCTAssertEqual(removed.text,"* literal\n> code")
        XCTAssertEqual((removed.text as NSString).substring(with:removed.selection),"literal")
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:"**",selection:NSRange(location:1,length:0)),[.bold])
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:"_**_",selection:NSRange(location:2,length:0)),[.bold,.italic])
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text:#"\**"#,selection:NSRange(location:2,length:0)).isEmpty)
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text:"word**word",selection:NSRange(location:5,length:0)).isEmpty)
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:"` ** `",selection:NSRange(location:3,length:0)),[.code])
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text:"👀",selection:NSRange(location:1,length:0)).isEmpty)
    }
    func testLineStyleSelectionAndQuotedInlineFormatting() {
        let text = "> *first*\n> second"
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:text,selection:(text as NSString).range(of:"first")),[.bold,.quote])
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:text,selection:NSRange(location:0,length:text.utf16.count)),[.quote])
        let list = "* first\n* second"
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:list,selection:NSRange(location:0,length:list.utf16.count)),[.bullet])
        XCTAssertTrue(ChatComposerFormatContext.activeStyles(text:list+"\nplain",selection:NSRange(location:0,length:list.utf16.count+6)).isEmpty)
        let multiline = "*first*\n\n*second*"
        XCTAssertEqual(ChatComposerFormatContext.activeStyles(text:multiline,selection:NSRange(location:0,length:multiline.utf16.count)),[.bold])
        let mixed = "*one*\n*two*\n*three*\nplain"
        XCTAssertFalse(ChatComposerFormatContext.activeStyles(text:mixed,selection:NSRange(location:0,length:mixed.utf16.count)).contains(.bold))
    }
    @MainActor func testUnfocusedComposerCannotConsumeFormattingShortcut() {
        let view = NativeComposerText.ComposerTextView(frame:.zero)
        var called = false
        view.onFormat = { _ in called = true }
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:0,windowNumber:0,context:nil,characters:"b",charactersIgnoringModifiers:"b",isARepeat:false,keyCode:11)!
        _ = view.performKeyEquivalent(with:event)
        XCTAssertFalse(called)
    }
    func testInlineWrapToggleAndNestedEmphasisPreserveSelectedContent() {
        let source = "Hello café 👀 world"
        let selected = (source as NSString).range(of:"café 👀")
        let bold = ChatComposerEdit.format(.bold,text:source,selection:selected)
        XCTAssertEqual(bold.text,"Hello *café 👀* world")
        XCTAssertEqual((bold.text as NSString).substring(with:bold.selection),"café 👀")
        let italic = ChatComposerEdit.format(.italic,text:bold.text,selection:bold.selection)
        XCTAssertEqual(italic.text,"Hello _*café 👀*_ world")
        XCTAssertEqual((italic.text as NSString).substring(with:italic.selection),"café 👀")
        let result = ChatMessageFormatting.inline(italic.text)
        XCTAssertEqual(String(result.characters),source)
        XCTAssertTrue(result.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true && $0.inlinePresentationIntent?.contains(.emphasized) == true })
        let removeItalic = ChatComposerEdit.format(.italic,text:italic.text,selection:italic.selection)
        XCTAssertEqual(removeItalic.text,bold.text)
        XCTAssertEqual(ChatComposerEdit.format(.bold,text:bold.text,selection:bold.selection).text,source)
    }
    func testEmptyInlineSelectionAndWhitespaceAreNotDuplicated() {
        let empty = ChatComposerEdit.format(.bold,text:"",selection:.init(location:0,length:0))
        XCTAssertEqual(empty.text,"**");XCTAssertEqual(empty.selection,.init(location:1,length:0))
        let spaces = ChatComposerEdit.format(.italic,text:"word  next",selection:.init(location:4,length:2))
        XCTAssertEqual(spaces.text,"word  __ next")
        let trim = ChatComposerEdit.format(.strike,text:"a word b",selection:.init(location:1,length:6))
        XCTAssertEqual(trim.text,"a ~word~ b")
    }
    func testListAndQuoteActOnWholeLinesAndMapCursor() {
        let source = "first line\nsecond line\nlast"
        let selected = (source as NSString).range(of:"line\nsecond")
        let list = ChatComposerEdit.format(.bullet,text:source,selection:selected)
        XCTAssertEqual(list.text,"* first line\n* second line\nlast")
        XCTAssertEqual(ChatComposerEdit.format(.bullet,text:list.text,selection:list.selection).text,source)
        let quote = ChatComposerEdit.format(.quote,text:"",selection:.init(location:0,length:0))
        XCTAssertEqual(quote.text,"> ");XCTAssertEqual(quote.selection,.init(location:2,length:0))
        let cursor = ChatComposerEdit.format(.bullet,text:"line",selection:.init(location:2,length:0))
        XCTAssertEqual(cursor.text,"* line");XCTAssertEqual(cursor.selection,.init(location:4,length:0))
    }
    func testCodeBlockRoundTripAndLiteralPayload() {
        let text = "let x = \"https://example.test\""
        let code = ChatComposerEdit.format(.codeBlock,text:text,selection:NSRange(location:0,length:text.utf16.count))
        XCTAssertEqual(code.text,"```\n"+text+"\n```")
        XCTAssertEqual(ChatMessageFormatting.blocks(code.text).first?.kind,.code)
        XCTAssertEqual(ChatComposerEdit.format(.codeBlock,text:code.text,selection:code.selection).text,text)
        let nested = ChatComposerEdit.format(.codeBlock,text:"```existing```",selection:.init(location:0,length:14))
        // An exactly selected code block now toggles off; a mixed selection
        // containing a fence must still never create nested fences.
        XCTAssertEqual(nested.text,"existing")
        let mixed = "before ```existing``` after"
        XCTAssertEqual(ChatComposerEdit.format(.codeBlock,text:mixed,selection:.init(location:0,length:mixed.utf16.count)).text,mixed)
    }
    func testMultilineInlineStylesAndInvalidUnicodeRange() {
        let source = "one\n\ntwo"
        let edit = ChatComposerEdit.format(.bold,text:source,selection:NSRange(location:0,length:source.utf16.count))
        XCTAssertEqual(edit.text,"*one*\n\n*two*")
        let invalid = ChatComposerEdit.format(.italic,text:"👀",selection:.init(location:1,length:0))
        XCTAssertEqual(invalid.text,"👀 __")
    }
}
