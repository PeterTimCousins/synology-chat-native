import XCTest
import SwiftUI
@testable import SynologyChatNative

final class ChatMessageFormattingTests: XCTestCase {
    @MainActor func testCursorFollowsWrappedLinkWithoutCoveringSurroundingText() async throws {
        guard #available(macOS 14, *) else { throw XCTSkip("Text layout requires macOS 14") }
        _ = NSApplication.shared
        let block = try XCTUnwrap(ChatMessageFormatting.blocks("See https://example.invalid/one/two/three/four/five/six/seven end").first)
        var opened: URL?
        let host = NSHostingView(rootView: NativeFormattedMessageBlock(block: block)
            .environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { opened = $0; return .handled })
            .frame(width: 180))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 150), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func surface(_ view: NSView) -> NativeLinkCursor.Surface? {
            if let cursor = view as? NativeLinkCursor.Surface { return cursor }
            return view.subviews.lazy.compactMap(surface).first
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let cursor = try XCTUnwrap(surface(host))
        let rects = try XCTUnwrap(cursor.rects)
        XCTAssertGreaterThan(rects.count, 1)
        XCTAssertFalse(rects.contains { $0.contains(CGPoint(x: 3, y: 6)) })
        XCTAssertTrue(rects.contains { $0.contains(CGPoint(x: 45, y: 6)) })
        XCTAssertTrue(rects.allSatisfy { cursor.bounds.intersects($0) })
        XCTAssertNil(cursor.hitTest(.zero))
        var pending: [AnyObject] = [host]
        var seen = Set<ObjectIdentifier>()
        while let item = pending.popLast() {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if item.accessibilityRole?() == .link {
                XCTAssertEqual(item.accessibilityPerformPress?(), true)
                break
            }
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        XCTAssertEqual(opened?.absoluteString, "https://example.invalid/one/two/three/four/five/six/seven")
    }

    func testOnlyMessagesOfAFewEmojiAreShownLarger() {
        func large(_ text: String) -> Bool { ChatMessageFormatting.isOnlyEmoji(ChatMessageFormatting.blocks(text)) }
        for text in ["👍", "🎉 🎉", "❤️", "👩‍👩‍👧", "🇬🇧", "1️⃣", ":smile:"] { XCTAssertTrue(large(text), text) }
        for text in ["", "ok 👍", "12", "#", "©", ":nothing_like_this:", "> 👍", "`👍` x", String(repeating: "👍", count: 13)] { XCTAssertFalse(large(text), text) }
    }
    func testCodeIsShownWithoutTheLineBreakBeforeItsClosingFence() throws {
        for (source, shown) in ["```\nlet a = 1\nprint(a)\n```": "let a = 1\nprint(a)", "```one```": "one", "```\ntwo\n\n```": "two\n", "```\r\nx\r\n```": "x"] {
            let block = try XCTUnwrap(ChatMessageFormatting.blocks(source).first)
            XCTAssertEqual(block.kind, .code); XCTAssertEqual(block.displayedCode, shown)
        }
    }

    func testANumberAfterAColonAndASpaceIsNotATime() {
        func linked(_ text: String) -> Bool { ChatDateLinks.render(AttributedString(text), enabled: true).runs.contains { $0.link != nil } }
        for text in ["Live check 10: 26 MB file", "Step 9 :30 parts", "Score 11: 15"] { XCTAssertFalse(linked(text), text) }
        for text in ["Meet at 10:26", "Tomorrow at 9:30 am", "Dec 22, 2026 at 10:26"] { XCTAssertTrue(linked(text), text) }
    }

    func testUserMentionProfilesUseTheAccountIDAndRespectRenderingBoundaries() throws {
        let names: [Int64: String] = [6: "same", 10: "same", 12: "unavailable"]
        let text = "@u:6 @u:10 @here @channel @u:12 @u:22 `@u:18`"
        let value = ChatMessageFormatting.inline(text, mentions: names, profileIDs: [6, 10, 18, 22])
        let links = NativeInlineLink.links(in: value)
        XCTAssertEqual(links.map(\.label), ["@same", "@same"])
        XCTAssertEqual(links.compactMap { ChatMentions.userID(from: $0.destination) }, [6, 10])
        XCTAssertTrue(NativeInlineLink.links(in: ChatMessageFormatting.inline(text, mentions: names)).isEmpty)

        XCTAssertTrue(ChatMentions.contains(6, in: ">>>\n* Review @u:6"))
        XCTAssertFalse(ChatMentions.contains(6, in: "`@u:6`\n```\n@u:6\n```"))
        XCTAssertFalse(ChatMentions.contains(6, in: "<https://example.com|@u:6> @u:60"))
        for raw in ["synology-chat-profile://user/0", "synology-chat-profile://user/06",
                    "synology-chat-profile://user/6?name=other", "https://user/6"] {
            XCTAssertNil(ChatMentions.userID(from: try XCTUnwrap(URL(string: raw))))
        }
    }

    func testSpacedOuterDelimitersPreserveInnerFormattingAndEscapes() {
        let cases: [(String, String, ChatComposerEdit.Style, InlinePresentationIntent)] = [
            ("Plain * _café 😀_ *", "Plain * café 😀 *", .italic, .emphasized),
            ("_ *café 😀* _", "_ café 😀 _", .bold, .stronglyEmphasized),
            ("*unfinished ~café 😀~ *", "*unfinished café 😀 *", .strike, .strikethrough)
        ]
        for (source, expected, style, intent) in cases {
            let value = ChatMessageFormatting.inline(source)
            XCTAssertEqual(String(value.characters), expected)
            XCTAssertEqual(value.runs.filter { $0.inlinePresentationIntent == intent }
                .map { String(value[$0.range].characters) }, ["café 😀"])
            let selection = (source as NSString).range(of: "café 😀")
            XCTAssertEqual(ChatComposerFormatContext.activeStyles(text: source, selection: selection), [style])
            let removed = ChatComposerEdit.format(style, text: source, selection: selection)
            XCTAssertEqual(removed.text, expected)
            XCTAssertEqual(removed.selection, (expected as NSString).range(of: "café 😀"))
        }
        XCTAssertEqual(String(ChatMessageFormatting.inline(#"*odd\* *"#).characters), "*odd* *")
    }

    @MainActor func testMountedCodeBlockExposesItsCopyButtonAndHonorsDisabledState() throws {
        let block = ChatMessageFormatting.Block(kind: .code, text: "return 42\n")
        let view = NativeFormattedMessageBlock(block: block)
        let host = NSHostingView(rootView: view.disabled(false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 140),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        func button(in view: NSView) -> NSButton? {
            if let control = view as? NSButton, control.accessibilityLabel() == "Copy code" { return control }
            return view.subviews.lazy.compactMap(button).first
        }
        host.layoutSubtreeIfNeeded()
        let enabled = try XCTUnwrap(button(in: host))
        XCTAssertTrue(enabled.isAccessibilityElement())
        XCTAssertEqual(enabled.accessibilityRole(), .button)
        XCTAssertTrue(enabled.isEnabled)
        host.rootView = view.disabled(true)
        host.layoutSubtreeIfNeeded()
        let disabled = try XCTUnwrap(button(in: host))
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertFalse(disabled.accessibilityPerformPress())
    }

    func testListSpacingMatchesTheOfficialMergedListWithoutChangingTheSource() {
        let first = ChatMessageFormatting.Block(kind: .bullet, text: "First")
        let second = ChatMessageFormatting.Block(kind: .bullet, text: "Second")
        let blank = ChatMessageFormatting.Block(kind: .paragraph, text: "")
        for newline in ["\n", "\r\n", "\r"] {
            let source = "* First" + newline + newline + "* Second"
            XCTAssertEqual(ChatMessageFormatting.blocks(source), [first, second])
            XCTAssertEqual(ChatFormattingLine.split(source).map { String($0.text) }, ["* First", "", "* Second"])
            XCTAssertEqual(ChatMessageFormatting.blocks(">>>" + source).first?.children, [first, second])
            XCTAssertEqual(ChatMessageFormatting.blocks("* First" + newline + newline), [first])
            XCTAssertEqual(ChatMessageFormatting.blocks("* First" + String(repeating: newline, count: 3) + "* Second"),
                           [first, blank, blank, second])
        }
        XCTAssertEqual(ChatMessageFormatting.blocks("* First\n\nBody"), [first, .init(kind: .paragraph, text: "Body")])
        XCTAssertEqual(ChatMessageFormatting.blocks("* First\n \n* Second"), [first, .init(kind: .paragraph, text: " "), second])
        XCTAssertEqual(ChatMessageFormatting.blocks(">Quote\n\n* Second"), [.init(kind: .quote, text: "Quote"), blank, second])
    }

    func testBlockMarkersRequireContentAndPreserveTheSourceWhenLiteral() {
        let bare = ">\n* \n`````` followed by text\n>>>"
        XCTAssertEqual(ChatMessageFormatting.blocks(bare), [
            .init(kind: .paragraph, text: ">"),
            .init(kind: .paragraph, text: "* "),
            .init(kind: .paragraph, text: "`````` followed by text"),
            .init(kind: .quote, text: ">>")
        ])
        XCTAssertEqual(NativeMessageCommands.excerpt(bare, mentions: [:]), ">")
        XCTAssertEqual(ChatMessageFormatting.blocks(">>>\n*  \n> \n```\n```").first?.children, [
            .init(kind: .paragraph, text: ""),
            .init(kind: .bullet, text: " "),
            .init(kind: .quote, text: " "),
            .init(kind: .code, text: "")
        ])
        let literalFence = "``````\nNext line\n```"
        XCTAssertEqual(ChatMessageFormatting.blocks(literalFence).map(\.kind), [.paragraph, .paragraph, .paragraph])
        XCTAssertFalse(ChatComposerFormatContext.activeStyles(text: literalFence, selection: NSRange(location: 3, length: 0)).contains(.codeBlock))
    }

    @MainActor func testOnlyInlineCodeGetsItsOwnBackground() throws {
        let marked = NativeFormattedMessageBlock.markingCode(in: ChatMessageFormatting.inline("Use `swift build` *now*", mentions: [:]))
        let shaded = marked.runs.filter { $0.backgroundColor != nil }.map { String(marked[$0.range].characters) }
        XCTAssertEqual(shaded, ["swift build"])
        XCTAssertEqual(String(marked.characters), "Use swift build now")
    }

    func testInlineCodeIsRecognizedBeforeEachFormOfEmphasis() {
        for (marker, intent): (String, InlinePresentationIntent) in [
            ("*", .stronglyEmphasized), ("_", .emphasized), ("~", .strikethrough)
        ] {
            let crossing = ChatMessageFormatting.inline(marker + "open `研究 😀` now" + marker)
            XCTAssertEqual(String(crossing.characters), marker + "open 研究 😀 now" + marker)
            let code = crossing.runs.filter { $0.inlinePresentationIntent != nil }
            XCTAssertEqual(code.count, 1)
            XCTAssertEqual(code.first?.inlinePresentationIntent, .code)
            XCTAssertEqual(code.first.map { String(crossing[$0.range].characters) }, "研究 😀")

            let adjacent = ChatMessageFormatting.inline(marker + "`研究 😀`" + marker)
            XCTAssertEqual(String(adjacent.characters), "`研究 😀`")
            XCTAssertTrue(adjacent.runs.allSatisfy { $0.inlinePresentationIntent == intent })
        }
        let successive = ChatMessageFormatting.inline("`code`*bold* _italic_ `literal *word*`")
        XCTAssertEqual(String(successive.characters), "codebold italic literal *word*")
        XCTAssertTrue(successive.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
    }

    func testCodeAndLabelledLinksKeepTheirOwnDelimitersAndActions() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/file"))
        let labelled = "<https://example.test/file|Open `file`>"
        let value = ChatMessageFormatting.inline("*see " + labelled + " here*")
        XCTAssertEqual(String(value.characters), "*see Open `file` here*")
        XCTAssertEqual(NativeInlineLink.links(in: value).map(\.label), ["Open `file`"])
        XCTAssertEqual(NativeInlineLink.links(in: value).map(\.destination), [url])
        XCTAssertTrue(value.runs.allSatisfy { $0.inlinePresentationIntent == nil })

        let code = ChatMessageFormatting.inline("`" + labelled.replacingOccurrences(of: "`file`", with: "file") + "`")
        XCTAssertEqual(String(code.characters), "<https://example.test/file|Open file>")
        XCTAssertTrue(code.runs.allSatisfy { $0.inlinePresentationIntent == .code && $0.link == nil })
    }

    func testHashtagsMentionsAndShortcodesSeparateEmphasisAtSourceBoundaries() {
        let tokens = [("#release", "#release"), ("@u:6", "@Café 😀"), ("@channel", "@channel"),
                      ("@here", "@here"), (":thumbsup_tone3:", "👍🏽"), (":unknown_fixture:", ":unknown_fixture:")]
        for marker in ["*", "_", "~"] {
            for (raw, expected) in tokens {
                let value = ChatMessageFormatting.inline(marker + "see " + raw + " now" + marker, mentions: [6:"Café 😀"])
                XCTAssertEqual(String(value.characters), marker + "see " + expected + " now" + marker)
                XCTAssertTrue(value.runs.allSatisfy { $0.inlinePresentationIntent == nil })
                XCTAssertEqual(value.runs.compactMap(\.link).compactMap(ChatHashtags.tag), raw == "#release" ? ["release"] : [])
            }
        }
        let adjacent = ChatMessageFormatting.inline("*@u:6* *#release* *:thumbsup_tone3:*", mentions: [6:"Café 😀"])
        XCTAssertEqual(String(adjacent.characters), "@u:6 #release *👍🏽*")
        XCTAssertTrue(adjacent.runs.allSatisfy { $0.link == nil && $0.backgroundColor == nil })
        let privateTag = ChatMessageFormatting.inline("*see #release now*", hashtagLinks: false)
        XCTAssertEqual(String(privateTag.characters), "*see #release now*")
        XCTAssertTrue(privateTag.runs.allSatisfy { $0.link == nil })
    }

    func testSocialTokensInsideCodeLabelsAndDetectedWebAddressesRemainLiteral() {
        let value = ChatMessageFormatting.inline("`#tag @u:6 :thumbsup_tone3:` <https://example.test|#tag @u:6 :thumbsup_tone3:>", mentions: [6:"Café"])
        XCTAssertEqual(String(value.characters), "#tag @u:6 :thumbsup_tone3: #tag @u:6 :thumbsup_tone3:")
        XCTAssertEqual(NativeInlineLink.links(in: value).map(\.label), ["#tag @u:6 :thumbsup_tone3:"])
        let web = "www.example.com/path/:smile:/end"
        let result = ChatMessageFormatting.inline("*visit " + web + " now*")
        XCTAssertEqual(String(result.characters), "visit " + web + " now")
        XCTAssertEqual(NativeInlineLink.links(in: result).map(\.label), [web])
        XCTAssertTrue(result.runs.allSatisfy { $0.inlinePresentationIntent == .stronglyEmphasized })
    }

    func testDatesInsideUsernamesStayInertAlongsideRealCalendarActions() throws {
        let names: [Int64: String] = [6:"Events 20 January 2030"]
        let value = ChatMessageFormatting.inline("Ask @u:6 about 15 January 2030", mentions: names, calendarLinks: true)
        XCTAssertEqual(String(value.characters), "Ask @Events 20 January 2030 about 15 January 2030")
        let links = NativeInlineLink.links(in: value)
        XCTAssertEqual(links.map(\.label), ["15 January 2030"])
        XCTAssertEqual(try XCTUnwrap(links.first.flatMap { ChatDateLinks.selection($0.destination) }).text, "15 January 2030")
        let mention = try XCTUnwrap(value.runs.first { $0.backgroundColor != nil })
        XCTAssertEqual(String(value[mention.range].characters), "@Events 20 January 2030")
        XCTAssertNil(mention.link)
    }

    func testBareURLsSeparateEmphasisAndPreserveTheirLinkActions() throws {
        for marker in ["*", "_", "~"] {
            for url in ["https://example.test/file", "http://example.test", "line://msg/text/hello"] {
                let source = marker + "visit " + url + " now" + marker
                let rendered = ChatMessageFormatting.inline(source)
                XCTAssertEqual(String(rendered.characters), source)
                XCTAssertTrue(rendered.runs.allSatisfy { $0.inlinePresentationIntent == nil })
                let links = NativeInlineLink.links(in: rendered)
                XCTAssertEqual(links.map(\.label), [url])
                XCTAssertEqual(links.map(\.destination), [try XCTUnwrap(URL(string: url))])
            }
        }
        let path = ChatMessageFormatting.inline("*https://example.test/file*")
        XCTAssertEqual(NativeInlineLink.links(in: path).map(\.label), ["https://example.test/file*"])
        for marker in ["*", "_", "~"] {
            let host = ChatMessageFormatting.inline(marker + "https://example.test" + marker)
            XCTAssertEqual(NativeInlineLink.links(in: host).map(\.label), ["https://example.test"])
        }
        for url in ["https://example.test?tag=結果", "https://example.test/#fragment"] {
            XCTAssertEqual(ChatMessageLinks.renderedDestinations(url), [try XCTUnwrap(URL(string: url))])
        }
    }

    func testRejectedBareDestinationsRemainLiteralAcrossFormatting() {
        for url in ["line://bad:443/https://nested.test/", "LINE://msg/https://nested.test/",
                    "https://user:password@host.test/", "https://host.test?%5Fsid=fixture", "https://host.test/%0A"] {
            let source = "*see " + url + " now*"
            let value = ChatMessageFormatting.inline(source)
            XCTAssertEqual(String(value.characters), source)
            XCTAssertTrue(value.runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent == nil })
        }
    }

    func testNetworkPathsPreserveEveryBackslashInPlainAndFormattedMessages() {
        let path = #"\\fileserver\shared\café"#
        for (source, intent): (String, InlinePresentationIntent?) in [
            (path, nil), ("*"+path+"*", .stronglyEmphasized),
            ("_"+path+"_", .emphasized), ("~"+path+"~", .strikethrough),
            ("`"+path+"`", .code)
        ] {
            let rendered = ChatMessageFormatting.inline(source)
            XCTAssertEqual(Data(String(rendered.characters).utf8), Data(path.utf8))
            XCTAssertTrue(rendered.runs.allSatisfy { $0.inlinePresentationIntent == intent && $0.link == nil })
        }
        for delimiter in ["*", "_", "~", "`"] {
            for count in 1...3 {
                let slashes = String(repeating: "\\", count: count)
                let source = delimiter + "path" + slashes + delimiter
                let value = ChatMessageFormatting.inline(source)
                XCTAssertEqual(String(value.characters), delimiter + "path" + String(slashes.dropLast()) + delimiter)
                XCTAssertTrue(value.runs.allSatisfy { $0.inlinePresentationIntent == nil })
            }
        }
    }

    func testEscapedBackticksAndTildesMatchTheOfficialMessageGrammar() {
        let literal = ChatMessageFormatting.inline(#"\`quote\` and \~approx\~"#)
        XCTAssertEqual(String(literal.characters), "`quote` and ~approx~")
        XCTAssertTrue(literal.runs.allSatisfy { $0.inlinePresentationIntent == nil })

        let source = #"`one \`tick\` \*literal\* https://example.test/code` after"#
        let value = ChatMessageFormatting.inline(source)
        XCTAssertEqual(String(value.characters), #"one `tick` \*literal\* https://example.test/code after"#)
        XCTAssertTrue(ChatMessageLinks.renderedDestinations(source).isEmpty)
        XCTAssertEqual(value.runs.filter { $0.inlinePresentationIntent == .code }.map {
            String(value[$0.range].characters)
        }, [#"one `tick` \*literal\* https://example.test/code"#])

        let strike = ChatMessageFormatting.inline(#"~price \~50~"#)
        XCTAssertEqual(String(strike.characters), "price ~50")
        XCTAssertTrue(strike.runs.allSatisfy { $0.inlinePresentationIntent == .strikethrough })
        for (source, expected) in [(#"`unclosed \`"#, "`unclosed `"), (#"~unclosed \~"#, "~unclosed ~")] {
            let value = ChatMessageFormatting.inline(source)
            XCTAssertEqual(String(value.characters), expected)
            XCTAssertTrue(value.runs.allSatisfy { $0.inlinePresentationIntent == nil })
        }
    }

    func testEscapedFenceCannotExposeCodeAsMessageTextOrLinks() {
        let body = #"example \``` inside"# + "\nhttps://example.test/code\n"
        let source = "```\n" + body + "```\nafter"
        XCTAssertEqual(ChatMessageFormatting.blocks(source), [
            .init(kind: .code, text: "example ``` inside\nhttps://example.test/code\n"),
            .init(kind: .paragraph, text: "after")
        ])
        XCTAssertTrue(ChatMessageLinks.renderedDestinations(source).isEmpty)
        XCTAssertEqual(ChatMessageFormatting.blocks(#"```one \````end"#), [
            .init(kind: .code, text: "one `"), .init(kind: .paragraph, text: "end")
        ])
    }

    func testInlineLinkActionsKeepVisibleLabelsAndOrderAcrossStyleRuns() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/review"))
        var first = AttributedString("Café ")
        first.link = url
        var emphasis = AttributedString("review")
        emphasis.link = url
        emphasis.inlinePresentationIntent = .stronglyEmphasized
        let second = ChatMessageFormatting.inline(" and <https://example.test/review|同じリンク> on 15 January 2030", calendarLinks: true)
        let links = NativeInlineLink.links(in: first + emphasis + second)
        XCTAssertEqual(links.map(\.label), ["Café review", "同じリンク", "15 January 2030"])
        XCTAssertEqual(Array(links.prefix(2)).map(\.destination), [url, url])
        XCTAssertEqual(ChatDateLinks.selection(try XCTUnwrap(links.last).destination)?.text, "15 January 2030")
        XCTAssertTrue(NativeInlineLink.links(in: ChatMessageFormatting.inline("`15 January 2030`", calendarLinks: true)).isEmpty)
    }
    func testMixedLineEndingsRenderQuotesListsAndLiteralCodeWithoutLeakingLinks() {
        let source = "Intro\r\n>>>* one\r\n> two\r```\r\nhttps://example.test/code :smile:\r\n```\r\nhttps://example.test/after"
        let blocks = ChatMessageFormatting.blocks(source)
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .quote])
        XCTAssertEqual(blocks.last?.children, [
            .init(kind: .bullet, text: "one"),
            .init(kind: .quote, text: " two"),
            .init(kind: .code, text: "https://example.test/code :smile:\r\n"),
            .init(kind: .paragraph, text: "https://example.test/after")
        ])
        XCTAssertEqual(ChatMessageLinks.renderedDestinations(source).map(\.absoluteString), ["https://example.test/after"])
    }

    func testVendorBlockGrammarAndLiteralUnclosedFences() {
        let blocks = ChatMessageFormatting.blocks("Hello\n* one\n* two\n> quoted\n```\nlet value = \"https://example.test\"\n```\nDone")
        XCTAssertEqual(blocks.map(\.kind), [.paragraph,.bullet,.bullet,.quote,.code,.paragraph])
        XCTAssertEqual(blocks[4].text, "let value = \"https://example.test\"\n")
        XCTAssertEqual(ChatMessageFormatting.blocks("```not closed").first?.kind, .paragraph)
        XCTAssertEqual(ChatMessageFormatting.blocks(">>>one\ntwo"), [.init(kind:.quote,text:"one\ntwo",children:[.init(kind:.paragraph,text:"one"),.init(kind:.paragraph,text:"two")])])
    }
    func testEmphasisNestingUnicodeAndVendorBoundaries() {
        let value = ChatMessageFormatting.inline("Café 👀 *bold _italic_* ~gone~")
        XCTAssertEqual(String(value.characters), "Café 👀 bold italic gone")
        let italic = value.runs.first { String(value[$0.range].characters) == "italic" }
        XCTAssertTrue(italic?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        XCTAssertTrue(italic?.inlinePresentationIntent?.contains(.emphasized) == true)
        XCTAssertTrue(value.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
        for text in ["word*bold*", "*bold*.", "* spaced *", "_unclosed", "**CommonMark**"] {
            XCTAssertEqual(String(ChatMessageFormatting.inline(text).characters),text)
        }
    }
    func testCodeAndEscapesDoNotGainLinksStylesOrEmoji() {
        let code = ChatMessageFormatting.inline("`https://example.test *literal* :smile:`")
        XCTAssertEqual(String(code.characters),"https://example.test *literal* :smile:")
        XCTAssertTrue(code.runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent == .code })
        XCTAssertEqual(String(ChatMessageFormatting.inline(#"\*literal\* \_under\_ \\"#).characters), #"*literal* _under_ \\"#)
        XCTAssertEqual(String(ChatMessageFormatting.inline("<script>alert(1)</script>").characters),"<script>alert(1)</script>")
    }
    func testLinksAndEmojiOutsideCodeKeepTheirMeaning() {
        let result = ChatMessageFormatting.inline("*Read this* <https://example.test|Public page> :thumbsup_tone3: https://example.test/:smile:")
        XCTAssertEqual(String(result.characters),"Read this Public page 👍🏽 https://example.test/:smile:")
        XCTAssertEqual(result.runs.compactMap(\.link).count,2)
        XCTAssertEqual(String(ChatMessageFormatting.inline(":not_a_known_emoji:").characters),":not_a_known_emoji:")
    }
    func testMultilineQuoteRetainsListAndCodeBlocksFromVendorChildGrammar() throws {
        // Cached MarkdownParser.blockRules calls parseBlock(quoteblock, true),
        // rather than parseToken: lists and fenced code remain distinct children.
        let source = "Before\n>>>* first\n* _second_\n```\nhttps://example.test *literal* :smile: @u:6 #tag\n```\nAfter"
        let blocks = ChatMessageFormatting.blocks(source)
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .quote])
        let children = try XCTUnwrap(blocks.last?.children)
        XCTAssertEqual(children.map(\.kind), [.bullet, .bullet, .code, .paragraph])
        XCTAssertEqual(children.map(\.text), ["first", "_second_", "https://example.test *literal* :smile: @u:6 #tag\n", "After"])
        XCTAssertTrue(children.allSatisfy { $0.children == nil })
        XCTAssertEqual(String(ChatMessageFormatting.inline(children[1].text).characters), "second")
        XCTAssertTrue(ChatMessageFormatting.inline(children[1].text).runs.contains { $0.inlinePresentationIntent == .emphasized })
    }

    func testMultilineQuoteDoesNotRecursivelyConsumeAnotherTripleMarker() throws {
        let blocks = ChatMessageFormatting.blocks(">>>outer\n>>>inner\n* following")
        let children = try XCTUnwrap(blocks.first?.children)
        XCTAssertEqual(children.map(\.kind), [.paragraph, .quote, .bullet])
        XCTAssertEqual(children.map(\.text), ["outer", ">>inner", "following"])
        XCTAssertTrue(children.allSatisfy { $0.children == nil }, "Vendor nested mode skips quoteblock but still allows ordinary > quotes")
    }

    func testOrdinaryQuoteRemainsInlineAndUnclosedFenceStaysLiteralInsideGroup() throws {
        let single = ChatMessageFormatting.blocks(">* first\n>```literal")
        XCTAssertEqual(single, [.init(kind: .quote, text: "* first"), .init(kind: .quote, text: "```literal")])
        let children = try XCTUnwrap(ChatMessageFormatting.blocks(">>>* first\n```not closed").first?.children)
        XCTAssertEqual(children, [.init(kind: .bullet, text: "first"), .init(kind: .paragraph, text: "```not closed")])
    }

    func testCodeFenceProtectsQuoteMarkersAndQuotedTextKeepsNativeConsumers() throws {
        let code = ChatMessageFormatting.blocks("```\n>>>* literal\n```\nDone")
        XCTAssertEqual(code, [.init(kind: .code, text: ">>>* literal\n"), .init(kind: .paragraph, text: "Done")])
        let children = try XCTUnwrap(ChatMessageFormatting.blocks(">>>* @u:6 #topic\n<https://example.test|Public page>").first?.children)
        XCTAssertEqual(children.map(\.text), ["@u:6 #topic", "<https://example.test|Public page>"])
        let link = ChatMessageFormatting.inline(children[1].text)
        XCTAssertEqual(String(link.characters), "Public page")
        XCTAssertEqual(link.runs.compactMap(\.link), [URL(string: "https://example.test")!])
        // The block parser never rewrites user identifiers or hashtag tokens;
        // the existing inline consumers retain responsibility for both.
        let text = ChatMessageFormatting.inline(children[0].text, mentions: [6: "Peter"], hashtagLinks: false)
        XCTAssertTrue(String(text.characters).contains("Peter"))
        XCTAssertTrue(String(text.characters).contains("#topic"))
    }

}
