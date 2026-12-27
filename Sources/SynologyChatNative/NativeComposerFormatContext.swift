import Foundation

/// Source ranges, rather than rendered string offsets: emoji, escaped text and
/// nested styles must not move the native editor's UTF-16 caret.
enum ChatComposerFormatContext {
    struct Span {
        let style: ChatComposerEdit.Style
        let outer: NSRange
        let content: NSRange
        func contains(_ selection:NSRange) -> Bool {
            selection == outer || (selection.location >= content.location && NSMaxRange(selection) <= NSMaxRange(content))
        }
        func removing(from text:String,selection:NSRange) -> ChatComposerEdit.Result {
            let source = text as NSString
            let body = source.substring(with:content)
            let replacement = source.replacingCharacters(in:outer,with:body)
            let selected = selection == outer ? content : selection
            return .init(text:replacement,selection:NSRange(location:outer.location + selected.location - content.location,length:selected.length))
        }
    }
    private static let emptyInline = try! NSRegularExpression(pattern:#"(?<!\S)(\*\*|__|~~|``)(?=\s|$)"#)

    struct ParsedDraft {
        var spans: [Span] = []
        var separators: [NSRange] = []
        var inlineTokens: [NSRange] = []
        /// The content of each line, and the ordinary text in it between tokens.
        var lines: [NSRange] = []
        var segments: [NSRange] = []
        /// Mentions of a person, which are stored as "@u:12".
        var people: [NSRange] = []
        /// The ends of addresses and hashtags, which would take in text that follows without a space.
        var openEnds: Set<Int> = []
    }

    static func parse(_ text: String) -> ParsedDraft {
        var draft = ParsedDraft()
        func readEmphasis(_ text:String,base:Int,depth:Int = 0) {
            guard depth < 8 else { return }
            let source = text as NSString
            let matches = ChatMessageFormatting.emphasisOrEscape.matches(in:text,range:NSRange(location:0,length:source.length))
            for match in matches {
                for index in 1...3 where match.range(at:index).location != NSNotFound {
                    let range = match.range(at:index),body = source.substring(with:range)
                    draft.spans.append(.init(style:[.bold,.italic,.strike][index-1],
                                       outer:NSRange(location:base+match.range.location,length:match.range.length),
                                       content:NSRange(location:base+range.location,length:range.length)))
                    readEmphasis(body,base:base+range.location,depth:depth+1)
                    break
                }
            }
            // Empty pairs are the insertion state produced by the toolbar.
            // Match only standalone pairs outside escaped/atomic tokens; nested
            // pairs are discovered in the same recursive scope as emphasis.
            for match in emptyInline.matches(in:text,range:NSRange(location:0,length:source.length)) {
                guard !matches.contains(where:{ NSIntersectionRange($0.range,match.range).length > 0 }),
                      let marker = source.substring(with:match.range).first,
                      let style = ChatComposerEdit.Style.allCases.first(where:{ $0.marker == String(marker) }) else { continue }
                draft.spans.append(.init(style:style,outer:NSRange(location:base+match.range.location,length:2),
                                   content:NSRange(location:base+match.range.location+1,length:0)))
            }
        }
        func readInline(_ text: String, base: Int) {
            let source = text as NSString
            draft.lines.append(NSRange(location: base, length: source.length))
            for fragment in ChatMessageFormatting.inlineFragments(in: text) {
                switch fragment {
                case .text(let range):
                    draft.segments.append(NSRange(location: base + range.location, length: range.length))
                    readEmphasis(source.substring(with: range), base: base + range.location)
                case .code(let outer, let content):
                    let range = NSRange(location: base + outer.location, length: outer.length)
                    draft.inlineTokens.append(range)
                    draft.spans.append(.init(style: .code, outer: range,
                        content: NSRange(location: base + content.location, length: content.length)))
                case .labelledLink(let range), .bareLink(let range), .hashtag(let range), .mention(let range), .shortcode(let range):
                    let token = NSRange(location: base + range.location, length: range.length)
                    draft.inlineTokens.append(token)
                    switch fragment {
                    case .bareLink, .hashtag: draft.openEnds.insert(NSMaxRange(token))
                    case .mention where source.substring(with: range).hasPrefix("@u:"): draft.people.append(token)
                    default: break
                    }
                }
            }
        }
        func readBlocks(_ text:Substring,base:Int,allowsMultilineQuote:Bool = true) {
            var rest = text,offset = base
            while !rest.isEmpty {
                if let end = ChatMessageFormatting.closingCodeFence(in: rest) {
                    let prefix = rest[..<end.lowerBound]
                    let raw = rest[rest.index(rest.startIndex,offsetBy:3)..<end.lowerBound]
                    let inner = raw.first?.isNewline == true ? raw.dropFirst() : raw
                    let body = inner.last?.isNewline == true ? inner.dropLast() : inner
                    let leading = raw[..<body.startIndex].utf16.count
                    draft.spans.append(.init(style:.codeBlock,outer:NSRange(location:offset,length:prefix.utf16.count+3),
                                       content:NSRange(location:offset+3+leading,length:body.utf16.count)))
                    offset += prefix.utf16.count+3;rest = rest[end.upperBound...]
                    if let ending = rest.first, ending.isNewline {
                        draft.separators.append(NSRange(location: offset, length: ending.utf16.count))
                        rest = rest.dropFirst(); offset += ending.utf16.count
                    }
                    continue
                }
                if allowsMultilineQuote, ChatMessageFormatting.startsMultilineQuote(rest) {
                    draft.separators.append(NSRange(location: offset, length: 3))
                    readBlocks(rest.dropFirst(3),base:offset+3,allowsMultilineQuote:false)
                    break
                }
                let sourceLine = ChatFormattingLine(takingFirstLineOf: &rest)
                let line = sourceLine.text
                let skip = sourceLine.inlineBlock.prefixLength
                if skip > 0 { draft.separators.append(NSRange(location: offset, length: skip)) }
                readInline(String(line.dropFirst(skip)),base:offset+skip)
                offset += line.utf16.count
                let ending = sourceLine.ending.utf16.count
                if ending > 0 { draft.separators.append(NSRange(location: offset, length: ending)) }
                offset += ending
            }
        }
        readBlocks(text[...],base:0)
        return draft
    }

    static func activeStyles(text:String,selection:NSRange) -> Set<ChatComposerEdit.Style> {
        guard ChatComposerEdit.validRange(selection,in:text) != nil else { return [] }
        let draft = parse(text)
        var styles = Set(draft.spans.filter { $0.style == .codeBlock && $0.contains(selection) }.map(\.style))
        let source = text as NSString
        for style in ChatComposerEdit.Style.allCases where ChatComposerStyleToggle(style, text: text, draft: draft)?.isActive(selection) == true { styles.insert(style) }
        // Quote/list buttons act on complete selected lines, just like format().
        // A code block is never interpreted as quote/list/emphasis syntax.
        guard !styles.contains(.codeBlock) else { return styles }
        let whole = source.lineRange(for:selection)
        let lines = ChatFormattingLine.split(source.substring(with: whole)).map(\.text)
        for style in [ChatComposerEdit.Style.quote, .bullet] {
            if lines.allSatisfy({ style.linePrefixLength(in: $0) > 0 }) { styles.insert(style) }
        }
        return styles
    }
}
