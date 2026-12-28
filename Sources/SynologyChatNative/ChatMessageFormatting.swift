import Foundation
import SwiftUI

/// A source line keeps its terminator for UTF-16 selection offsets and lossless edits.
struct ChatFormattingLine {
    let text: Substring
    let ending: Substring

    /// A single-line quote or list item needs at least one character after its marker.
    var inlineBlock: (kind: ChatMessageFormatting.Block.Kind, prefixLength: Int) {
        if text.hasPrefix(">"), text != ">" { return (.quote, 1) }
        if text.hasPrefix("* "), text != "* " { return (.bullet, 2) }
        return (.paragraph, 0)
    }

    init(takingFirstLineOf source: inout Substring) {
        let end = source.firstIndex(where: \.isNewline) ?? source.endIndex
        let next = end == source.endIndex ? end : source.index(after: end)
        text = source[..<end]
        ending = source[end..<next]
        source = source[next...]
    }

    static func split(_ text: String) -> [Self] {
        var rest = text[...]
        var lines: [Self] = []
        repeat { lines.append(Self(takingFirstLineOf: &rest)) } while !rest.isEmpty
        return lines
    }
}

/// Synology's small message dialect, rather than CommonMark. Text never passes
/// through an HTML renderer. Code and escaped delimiters remain literal.
enum ChatMessageFormatting {
    struct Block: Equatable {
        enum Kind { case paragraph, quote, bullet, code }
        let kind: Kind
        let text: String
        /// Only a >>> quote owns block children. An ordinary > quote is inline.
        let children: [Block]?
        init(kind: Kind, text: String, children: [Block]? = nil) {
            self.kind = kind; self.text = text; self.children = children
        }
        /// The line break before the closing fence ends the last line and does not start an empty one.
        var displayedCode: String { text.last?.isNewline == true ? String(text.dropLast()) : text }
    }
    /// Escaping one backtick leaves the following backticks available to start a fence.
    static func firstCodeFence(in text: Substring) -> Range<String.Index>? {
        var remaining = text
        while let fence = remaining.range(of: "```") {
            if !text[..<fence.lowerBound].hasSuffix("\\") { return fence }
            remaining = text[text.index(after: fence.lowerBound)...]
        }
        return nil
    }

    static func closingCodeFence(in source: Substring) -> Range<String.Index>? {
        guard source.hasPrefix("```") else { return nil }
        let content = source.dropFirst(3)
        guard !content.hasPrefix("```") else { return nil }
        return firstCodeFence(in: content)
    }

    static func startsMultilineQuote(_ source: Substring) -> Bool {
        source.hasPrefix(">>>") && source != ">>>"
    }

    private static func codeText(_ source: String) -> String {
        source.replacingOccurrences(of: "\\`", with: "`", options: .literal)
    }

    static func blocks(_ text: String) -> [Block] { blocks(text, allowsMultilineQuote: true) }
    /// Plain lines that follow each other are drawn as one text, because a selection cannot leave the text it began in.
    static func passages(_ blocks: [Block]) -> [(block: Block, following: [String])] {
        var result: [(block: Block, following: [String])] = []
        for block in blocks {
            if block.kind == .paragraph, let last = result.last, last.block.kind == .paragraph { result[result.count - 1].following.append(block.text) }
            else { result.append((block, [])) }
        }
        return result
    }
    private static func blocks(_ text: String, allowsMultilineQuote: Bool) -> [Block] {
        var result: [Block] = []
        var rest = text[...]
        while !rest.isEmpty {
            if let end = closingCodeFence(in: rest) {
                var code = String(rest[rest.index(rest.startIndex, offsetBy: 3)..<end.lowerBound])
                // HTML pre (used by the official client) suppresses the first newline.
                if code.first?.isNewline == true { code.removeFirst() }
                result.append(.init(kind: .code, text: codeText(code)))
                rest = rest[end.upperBound...]
                if rest.first?.isNewline == true { rest = rest.dropFirst() }
                continue
            }
            if allowsMultilineQuote, startsMultilineQuote(rest) {
                let quoted = String(rest.dropFirst(3))
                // The vendor parser calls parseBlock(child, true): retain lists,
                // code and ordinary quotes, but do not consume another >>> group.
                result.append(.init(kind: .quote, text: quoted,
                                    children: blocks(quoted, allowsMultilineQuote: false)))
                break
            }
            let line = ChatFormattingLine(takingFirstLineOf: &rest)
            let block = line.inlineBlock
            result.append(.init(kind: block.kind, text: String(line.text.dropFirst(block.prefixLength))))
            // Synology's mergeList ignores one empty line immediately after a list item.
            // Longer breaks and lines containing spaces remain part of the message.
            if block.kind == .bullet, rest.first?.isNewline == true {
                let afterBlank = rest.dropFirst()
                if afterBlank.first?.isNewline != true { rest = afterBlank }
            }
        }
        return result
    }
    enum InlineFragment {
        case text(NSRange)
        case code(outer: NSRange, content: NSRange)
        case labelledLink(NSRange)
        case bareLink(NSRange)
        case hashtag(NSRange)
        case mention(NSRange)
        case shortcode(NSRange)
    }

    // The host ends before surrounding punctuation. A path can itself contain
    // markdown delimiters. Keep explicit query strings and fragments with their
    // destination, including session-bearing URLs that navigation must reject.
    private static let hostLabel = #"[\p{L}\p{N}][\p{L}\p{M}\p{N}_-]*"#
    // A terminal underscore or hyphen can be adjacent punctuation. Keep it
    // inside the authority when a port, path, query or fragment follows.
    private static let webHost = #"(?:\[[A-Za-z0-9:.%_-]+\]|"# + hostLabel
        + #"(?:(?:\."# + hostLabel + #")+(?:(?<![_-])|(?=[:/?#])))?)"#
    private static let bareLink = #"https?://(?:[^\s<>/?#]*@)?"# + webHost + #"(?::[0-9]+)?(?:[/?#][^\s<>]*)?|(?i:line)://[^\s<>]+"#

    // Named tokens keep ownership of their source before emphasis removes any
    // delimiters. Mentions and hashtags require a source word boundary.
    private static let inlineTokens = try! NSRegularExpression(pattern: [
        #"(?<!\S)`(?<code>(?:\\`|[^`\n])++)`"#,
        "(?<labelled>(?i:" + ChatMessageLinks.labelledLinks.pattern + "))",
        "(?<bare>" + bareLink + ")",
        "(?<hashtag>" + ChatHashtags.inlinePattern + ")",
        #"(?<!\S)(?<mention>@u:[0-9]+|@channel|@here)"#,
        #"(?<shortcode>:[A-Za-z0-9_+\-]+:)"#
    ].joined(separator: "|"))

    /// A sentence can end right after an address. Its punctuation, and a bracket that the address does not open, are not part of it.
    private static func bareLinkLength(in raw: String) -> Int {
        var link = Substring(raw)
        guard link.lowercased().hasPrefix("http") else { return raw.utf16.count }
        // Counted once, because a message can end in thousands of brackets.
        var counts: [Character: Int] = [:]
        for character in link where "()[]{}".contains(character) { counts[character, default: 0] += 1 }
        while let last = link.last {
            if ".,;!?\"'”’…".contains(last) { link.removeLast(); continue }
            // "See https://example.test: it…", but an address can end in ":smile:".
            if last == ":", !endsInShortcode(link) { link.removeLast(); continue }
            if let open = [")": "(", "]": "[", "}": "{"][last], let open = open.first,
               counts[last, default: 0] > counts[open, default: 0] { link.removeLast(); counts[last, default: 0] -= 1; continue }
            break
        }
        return link.utf16.count
    }

    /// Reads back from the last colon only as far as the name goes, because a message can end in thousands of colons.
    private static func endsInShortcode(_ link: Substring) -> Bool {
        let before = link.dropLast()
        guard let start = before.lastIndex(where: { !($0.isASCII && ($0.isLetter || $0.isNumber) || "_+-".contains($0)) }) else { return false }
        return before[start] == ":" && before.index(after: start) < before.endIndex
    }

    static func inlineFragments(in text: String) -> [InlineFragment] {
        let length = text.utf16.count
        var fragments: [InlineFragment] = []
        var cursor = 0
        lazy var mayContainWebAddress = text.contains(".") || text.contains("://")
        lazy var webRanges = ChatMessageLinks.detectedWebLinks(in: text).map(\.range)
        var webIndex = 0
        for token in inlineTokens.matches(in: text, range: NSRange(location: 0, length: length)) {
            if token.range(withName: "shortcode").location != NSNotFound && mayContainWebAddress {
                // macOS also links scheme-free web addresses in ordinary text.
                // A shortcode inside such a path belongs to that link.
                while webIndex < webRanges.count && NSMaxRange(webRanges[webIndex]) <= token.range.location { webIndex += 1 }
                if webIndex < webRanges.count && NSIntersectionRange(webRanges[webIndex], token.range).length > 0 { continue }
            }
            if cursor < token.range.location {
                fragments.append(.text(NSRange(location: cursor, length: token.range.location - cursor)))
            }
            let content = token.range(withName: "code")
            if content.location != NSNotFound {
                fragments.append(.code(outer: token.range, content: content))
            } else if token.range(withName: "labelled").location != NSNotFound {
                fragments.append(.labelledLink(token.range))
            } else if token.range(withName: "bare").location != NSNotFound {
                let link = NSRange(location: token.range.location, length: bareLinkLength(in: (text as NSString).substring(with: token.range)))
                fragments.append(.bareLink(link))
                cursor = NSMaxRange(link)
                continue
            } else if token.range(withName: "hashtag").location != NSNotFound {
                fragments.append(.hashtag(token.range))
            } else if token.range(withName: "mention").location != NSNotFound {
                fragments.append(.mention(token.range))
            } else {
                fragments.append(.shortcode(token.range))
            }
            cursor = NSMaxRange(token.range)
        }
        if cursor < length { fragments.append(.text(NSRange(location: cursor, length: length - cursor))) }
        return fragments
    }

    /// A message of a few emoji and nothing else is shown larger.
    static func isOnlyEmoji(_ blocks: [Block]) -> Bool {
        guard blocks.count == 1, let block = blocks.first, case .paragraph = block.kind, block.text.utf16.count < 400 else { return false }
        // Written as a character or by name, such as ":smile:".
        let shown = inline(block.text, hashtagLinks: false).characters.filter { !$0.isWhitespace }
        return (1...12).contains(shown.count) && shown.allSatisfy { character in
            let scalars = character.unicodeScalars
            return scalars.first?.properties.isEmojiPresentation == true || (scalars.count > 1 && scalars.first?.properties.isEmoji == true && scalars.first?.isASCII == false)
                || scalars.contains { $0.value == 0x20E3 }
        }
    }
    static func inline(_ text: String, mentions: [Int64: String] = [:], hashtagLinks: Bool = true, calendarLinks: Bool = false, highlightBroadcastMentions: Bool = true, profileIDs: Set<Int64> = [], sent: Date? = nil) -> AttributedString {
        let source = text as NSString
        var result = AttributedString()
        for fragment in inlineFragments(in: text) {
            switch fragment {
            case .text(let range):
                // Calendar detection applies to message text before a username
                // or another inline token contributes its displayed label.
                let value = parseEmphasis(source.substring(with: range), depth: 0)
                result += ChatDateLinks.render(value, enabled: calendarLinks, sent: sent)
            case .code(_, let content):
                var code = AttributedString(codeText(source.substring(with: content)))
                code.inlinePresentationIntent = .code
                result += code
            case .labelledLink(let range):
                result += ChatMessageLinks.attributed(source.substring(with: range))
            case .bareLink(let range):
                let raw = source.substring(with: range)
                var value = AttributedString(raw)
                value.link = ChatMessageLinks.messageURL(raw)
                result += value
            case .hashtag(let range):
                result += ChatHashtags.attributed(source.substring(with: range), enabled: hashtagLinks)
            case .mention(let range):
                let token = source.substring(with: range)
                result += highlightBroadcastMentions || token.hasPrefix("@u:") ? ChatMentions.attributed(token, names: mentions, profileIDs: profileIDs) : AttributedString(token)
            case .shortcode(let range):
                let raw = source.substring(with: range)
                result += AttributedString(ChatReactionKind(rawValue: String(raw.dropFirst().dropLast()))?.emoji ?? raw)
            }
        }
        return result
    }

    // Shared with the composer so source selections and visible styles agree.
    // A backslash before another backslash stays literal.
    static let emphasisOrEscape: NSRegularExpression = {
        let styles = ["*", "_", "~"].map { marker in
            let delimiter = NSRegularExpression.escapedPattern(for: marker)
            // Reject a spaced opening or closing marker before it can consume a valid inner style.
            return #"(?<!\S)\#(delimiter)(?!\s)((?:\\\#(delimiter)|[^\#(delimiter)\n])++)(?<!\s)\#(delimiter)(?=\s|$)"#
        }
        return try! NSRegularExpression(pattern: ([#"\\[&*_`~]"#] + styles).joined(separator: "|"))
    }()
    private static func parseEmphasis(_ text: String, depth: Int) -> AttributedString {
        guard depth < 8 else { return ChatMessageLinks.attributed(text) }
        // Inline styles have whitespace boundaries in the official grammar.
        // Escaped characters are consumed before delimiters; code is atomic.
        let ns = text as NSString
        var result = AttributedString(); var cursor = 0
        for match in emphasisOrEscape.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor { result += ChatMessageLinks.attributed(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))) }
            if ns.substring(with: match.range).hasPrefix("\\") {
                result += AttributedString(String(ns.substring(with: match.range).dropFirst()))
            } else {
                for index in 1...3 where match.range(at: index).location != NSNotFound {
                    let value = ns.substring(with: match.range(at: index))
                    var segment = parseEmphasis(value, depth: depth + 1)
                    let intent: InlinePresentationIntent = [.stronglyEmphasized, .emphasized, .strikethrough][index - 1]
                    for run in segment.runs {
                        var flags = run.inlinePresentationIntent ?? []
                        flags.insert(intent)
                        segment[run.range].inlinePresentationIntent = flags
                    }
                    result += segment
                    break
                }
            }
            cursor = NSMaxRange(match.range)
        }
        if cursor < ns.length { result += ChatMessageLinks.attributed(ns.substring(from: cursor)) }
        return result
    }

}

struct NativeInlineLink: Equatable {
    let label: String
    let destination: URL

    static func links(in value: AttributedString) -> [Self] {
        value.runs[\.link].compactMap { destination, range in
            destination.map { Self(label: String(value[range].characters), destination: $0) }
        }
    }
}

struct NativeInlineLinksPreference: PreferenceKey {
    static let defaultValue: [NativeInlineLink] = []
    static func reduce(value: inout [NativeInlineLink], nextValue: () -> [NativeInlineLink]) {
        value.append(contentsOf: nextValue())
    }
}

struct NativeFormattedMessageBlock: View {
    let block: ChatMessageFormatting.Block
    var following: [String] = []
    var mentions: [Int64: String] = [:]
    var hashtagLinks = true
    var calendarLinks = false
    var highlightBroadcastMentions = true
    var profileIDs: Set<Int64> = []
    /// When the message was written, because "tomorrow" counts from there.
    var sent: Date?
    @Environment(\.openURL) private var openURL
    private func line(_ text: String) -> AttributedString {
        ChatMessageFormatting.inline(text, mentions: mentions, hashtagLinks: hashtagLinks, calendarLinks: calendarLinks, highlightBroadcastMentions: highlightBroadcastMentions, profileIDs: profileIDs, sent: sent)
    }
    @ViewBuilder private var inlineText: some View {
        // Formatting never runs on into the next line, so each line is read by itself.
        let value = following.reduce(line(block.text)) { $0 + AttributedString("\n") + line($1) }
        let marked = Self.markingCode(in: value)
        let links = NativeInlineLink.links(in: value)
        if !links.isEmpty {
            NativeSelectableLinkText(value: marked).accessibilityRepresentation {
                VStack(alignment: .leading) {
                    Text(verbatim: String(value.characters))
                    ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                        Button { openURL(link.destination) } label: { Text(verbatim: link.label) }
                            .accessibilityRemoveTraits(.isButton)
                            .accessibilityAddTraits(.isLink)
                            .accessibilityValue(Text(verbatim: link.destination.absoluteString))
                    }
                }
            }.preference(key: NativeInlineLinksPreference.self, value: links)
        } else { Text(marked).textSelection(.enabled) }
    }
    /// Inline code gets its own background; the fixed-width font alone is easy to miss.
    static func markingCode(in value: AttributedString) -> AttributedString {
        var value = value
        for run in value.runs where run.inlinePresentationIntent?.contains(.code) == true {
            value[run.range].backgroundColor = NativeChatColors.elevated
            value[run.range].foregroundColor = NativeChatColors.code
        }
        return value
    }
    var body: some View {
        // Adjacent timestamp and paragraph text can otherwise become one
        // accessibility element, stripping the individual link actions.
        content.accessibilityElement(children: .contain)
    }
    @ViewBuilder private var content: some View {
        switch block.kind {
        case .paragraph:
            inlineText.frame(maxWidth: .infinity, alignment: .leading)
        case .bullet:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•").accessibilityHidden(true)
                inlineText
            }.frame(maxWidth: .infinity, alignment: .leading)
        case .quote:
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2).fill(NativeChatColors.muted.opacity(0.5)).frame(width: 3)
                if let children = block.children {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(ChatMessageFormatting.passages(children).enumerated()), id: \.offset) { _, child in
                            // Erase the recursive branch while keeping the same
                            // literal-code/link/mention renderers at every level.
                            AnyView(NativeFormattedMessageBlock(block: child.block, following: child.following, mentions: mentions,
                                hashtagLinks: hashtagLinks, calendarLinks: calendarLinks, highlightBroadcastMentions: highlightBroadcastMentions, profileIDs: profileIDs, sent: sent))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    inlineText.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.fixedSize(horizontal: false, vertical: true).padding(.vertical, 3)
        case .code:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Code").font(.caption).foregroundColor(NativeChatColors.muted)
                    Spacer()
                    NativeCopyCodeButton(code: block.displayedCode).fixedSize()
                }
                ScrollView(.horizontal) {
                    Text(verbatim: block.displayedCode).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }.padding(12).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }
}

private struct NativeCopyCodeButton: NSViewRepresentable {
    let code: String
    @Environment(\.isEnabled) private var isEnabled

    final class Button: NSButton {
        var code = ""

        @objc func copyCode() {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled else { return false }
            copyCode()
            return true
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.setButtonType(.momentaryPushIn)
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.isBordered = false
        button.controlSize = .small
        button.font = .preferredFont(forTextStyle: .caption1)
        button.contentTintColor = NSColor(NativeChatColors.accent)
        button.target = button
        button.action = #selector(Button.copyCode)
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.title = NativeLocalizedStrings.text("Copy")
        button.setAccessibilityLabel(NativeLocalizedStrings.text("Copy code"))
        button.code = code
        button.isEnabled = isEnabled
    }
}
