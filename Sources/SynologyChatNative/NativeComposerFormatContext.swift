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

    private struct ParsedDraft {
        var spans: [Span] = []
        var separators: [NSRange] = []
        var inlineTokens: [NSRange] = []
    }

    private static func parse(_ text: String) -> ParsedDraft {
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
            for fragment in ChatMessageFormatting.inlineFragments(in: text) {
                switch fragment {
                case .text(let range):
                    readEmphasis(source.substring(with: range), base: base + range.location)
                case .code(let outer, let content):
                    let range = NSRange(location: base + outer.location, length: outer.length)
                    draft.inlineTokens.append(range)
                    draft.spans.append(.init(style: .code, outer: range,
                        content: NSRange(location: base + content.location, length: content.length)))
                case .labelledLink(let range), .bareLink(let range), .hashtag(let range), .mention(let range), .shortcode(let range):
                    draft.inlineTokens.append(NSRange(location: base + range.location, length: range.length))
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

    static func toggleParsedStyle(_ style: ChatComposerEdit.Style, text: String, selection: NSRange) -> ChatComposerEdit.Result? {
        guard let range = ChatComposerEdit.validRange(selection, in: text) else { return nil }
        let draft = parse(text)
        let context = DraftSelection(text: text, selection: selection, draft: draft)
        if let marker = style.marker, context.usesRuns(for: style, multiline: text[range].contains(where: \.isNewline)) {
            return context.toggling(style, marker: marker)
        }
        return draft.spans.filter { $0.style == style && $0.contains(selection) }
            .min { $0.outer.length < $1.outer.length }?.removing(from: text, selection: selection)
    }

    /// Ranges refer to the untouched draft, including delimiters outside a partial selection.
    private struct DraftSelection {
        let text: String
        let selection: NSRange
        let draft: ParsedDraft

        func usesRuns(for style: ChatComposerEdit.Style, multiline: Bool) -> Bool {
            multiline || (style != .code && draft.inlineTokens.contains { NSIntersectionRange($0, selection).length > 0 })
        }

        private func coverage(of style: ChatComposerEdit.Style) -> (styled: [Span], plain: [NSRange]) {
            var styled: [Span] = []
            var excluded = draft.separators
            if style != .code { excluded += draft.inlineTokens }
            for span in draft.spans where NSIntersectionRange(span.outer, selection).length > 0 {
                if span.style == style, NSIntersectionRange(span.content, selection).length > 0 {
                    styled.append(span)
                }
                if span.style == style || span.style == .code || span.style == .codeBlock {
                    excluded.append(span.outer)
                } else {
                    // Keep other styles' syntax intact and nest inside their content.
                    excluded.append(NSRange(location: span.outer.location, length: span.content.location - span.outer.location))
                    excluded.append(NSRange(location: NSMaxRange(span.content), length: NSMaxRange(span.outer) - NSMaxRange(span.content)))
                }
            }
            let source = text as NSString
            let nonspace = CharacterSet.whitespacesAndNewlines.inverted
            var plain: [NSRange] = []
            var cursor = selection.location
            func appendText(until end: Int) {
                guard cursor < end else { return }
                let gap = NSRange(location: cursor, length: end - cursor)
                let first = source.rangeOfCharacter(from: nonspace, options: [], range: gap)
                guard first.location != NSNotFound else { return }
                let last = source.rangeOfCharacter(from: nonspace, options: .backwards, range: gap)
                plain.append(NSUnionRange(first, last))
            }
            for mask in excluded.sorted(by: { $0.location < $1.location }) {
                let overlap = NSIntersectionRange(mask, selection)
                guard overlap.length > 0 else { continue }
                appendText(until: overlap.location)
                cursor = max(cursor, NSMaxRange(overlap))
            }
            appendText(until: NSMaxRange(selection))
            return (styled, plain)
        }

        func isActive(_ style: ChatComposerEdit.Style) -> Bool {
            let runs = coverage(of: style)
            return !runs.styled.isEmpty && runs.plain.isEmpty
        }

        func toggling(_ style: ChatComposerEdit.Style, marker: String) -> ChatComposerEdit.Result {
            let runs = coverage(of: style)
            var edits: [(range: NSRange, replacement: String)] = []
            if runs.plain.isEmpty {
                for span in runs.styled {
                    edits.append((NSRange(location: span.outer.location, length: 1), ""))
                    edits.append((NSRange(location: NSMaxRange(span.outer) - 1, length: 1), ""))
                }
            } else {
                let tokens = style == .code ? [] : draft.inlineTokens
                let openings = Set(draft.spans.map { $0.content.location } + draft.separators.map(NSMaxRange) + tokens.map(NSMaxRange))
                let closings = Set(draft.spans.map { NSMaxRange($0.content) } + tokens.map(\.location))
                for gap in runs.plain {
                    guard let range = Range(gap, in: text) else { continue }
                    let before = !openings.contains(gap.location) && text[..<range.lowerBound].last?.isWhitespace == false
                    let after = !closings.contains(NSMaxRange(gap)) && text[range.upperBound...].first?.isWhitespace == false
                    edits.append((NSRange(location: gap.location, length: 0), before ? " " + marker : marker))
                    edits.append((NSRange(location: NSMaxRange(gap), length: 0), after ? marker + " " : marker))
                }
            }

            let result = NSMutableString(string: text)
            var start = selection.location, end = NSMaxRange(selection)
            // Right-to-left edits keep all remaining source offsets valid. New
            // markers at the selection boundaries stay selected for the next toggle.
            for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
                result.replaceCharacters(in: edit.range, with: edit.replacement)
                let delta = edit.replacement.utf16.count - edit.range.length
                if edit.range.location < start { start += delta }
                if edit.range.location < end || (edit.range.location == end && edit.range.length == 0) { end += delta }
            }
            return .init(text: result as String, selection: NSRange(location: start, length: end - start))
        }
    }

    static func activeStyles(text:String,selection:NSRange) -> Set<ChatComposerEdit.Style> {
        guard ChatComposerEdit.validRange(selection,in:text) != nil else { return [] }
        let draft = parse(text)
        var styles = Set(draft.spans.filter { $0.contains(selection) }.map(\.style))
        let source = text as NSString
        let selectedText = source.substring(with:selection)
        let multiline = selectedText.contains(where: \.isNewline)
        let context = DraftSelection(text: text, selection: selection, draft: draft)
        for style in ChatComposerEdit.Style.allCases where style.marker != nil && context.usesRuns(for: style, multiline: multiline) {
            if context.isActive(style) { styles.insert(style) }
        }
        // Quote/list buttons act on complete selected lines, just like format().
        // Literal code is never interpreted as quote/list/emphasis syntax.
        guard !styles.contains(.codeBlock),!styles.contains(.code) else { return styles }
        let whole = source.lineRange(for:selection)
        let lines = ChatFormattingLine.split(source.substring(with: whole)).map(\.text)
        for style in [ChatComposerEdit.Style.quote, .bullet] {
            if lines.allSatisfy({ style.linePrefixLength(in: $0) > 0 }) { styles.insert(style) }
        }
        return styles
    }
}
