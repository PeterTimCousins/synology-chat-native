import Foundation

/// The rule of the Bold, Italic, Strikethrough and Inline code buttons.
///
/// A style covers whole words, because the message grammar has no style inside a word. It is put around each
/// stretch of the selection that can carry it: never across a line, a link, a name, or the edge of another style.
/// The style's own character inside such a stretch is escaped. If every stretch already has the style, the
/// button takes it off again, together with those escapes. An edit that the parser would not show as intended is not made.
struct ChatComposerStyleToggle {
    typealias Span = ChatComposerFormatContext.Span
    let text: String
    let draft: ChatComposerFormatContext.ParsedDraft
    let style: ChatComposerEdit.Style
    private let source: NSString
    private let marker: String
    private let spans: [Span]

    init?(_ style: ChatComposerEdit.Style, text: String, draft: ChatComposerFormatContext.ParsedDraft) {
        guard let marker = style.marker else { return nil }
        self.style = style; self.text = text; self.draft = draft; self.marker = marker
        source = text as NSString
        spans = draft.spans.filter { $0.content.length > 0 }
    }

    /// The stretches a selection would still have to give this style, and the parts that have it.
    func plan(_ selection: NSRange) -> (pieces: [NSRange], styled: [Span]) {
        let styled = spans.filter { $0.style == style && NSIntersectionRange($0.content, selection).length > 0 }
        return (style == .code ? codePieces(selection) : emphasisPieces(selection), styled)
    }

    func isActive(_ selection: NSRange) -> Bool {
        if selection.length == 0 { return draft.spans.contains { $0.style == style && $0.contains(selection) } }
        let plan = plan(selection)
        return plan.pieces.isEmpty && !plan.styled.isEmpty
    }

    func toggled(_ selection: NSRange) -> ChatComposerEdit.Result {
        let unchanged = ChatComposerEdit.Result(text: text, selection: selection)
        let words = trimmed(selection)
        if selection.length > 0, words != nil || source.rangeOfCharacter(from: .newlines, options: [], range: selection).location != NSNotFound
            || spans.contains(where: { $0.style == style && NSIntersectionRange($0.content, selection).length > 0 }) {
            let plan = plan(selection)
            if !plan.pieces.isEmpty {
                let within = plan.styled.isEmpty && plan.pieces.count == 1 ? words.flatMap { NSUnionRange($0, plan.pieces[0]) == plan.pieces[0] ? $0 : nil } : nil
                return adding(plan.pieces, selection: within ?? selection, inside: within != nil) ?? unchanged
            }
            return plan.styled.isEmpty ? unchanged : removing(plan.styled, selection: selection)
        }
        // Without selected text the button acts at the insertion point.
        let caret = NSMaxRange(selection)
        if let span = draft.spans.filter({ $0.style == style && $0.contains(NSRange(location: caret, length: 0)) }).min(by: { $0.outer.length < $1.outer.length }) {
            return removing([span], selection: NSRange(location: caret, length: 0))
        }
        return atCaret(caret) ?? .init(text: text, selection: NSRange(location: caret, length: 0))
    }

    // MARK: Which stretches

    private func isSpace(_ offset: Int) -> Bool {
        guard let scalar = Unicode.Scalar(source.character(at: offset)) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }
    private func trimmed(_ range: NSRange) -> NSRange? {
        var start = range.location, end = NSMaxRange(range)
        while start < end, isSpace(start) { start += 1 }
        while end > start, isSpace(end - 1) { end -= 1 }
        return start < end ? NSRange(location: start, length: end - start) : nil
    }
    private func widened(_ range: NSRange, in container: NSRange, stoppingAt edges: Set<Int> = []) -> NSRange {
        var start = range.location, end = NSMaxRange(range)
        while start > container.location, !edges.contains(start), !isSpace(start - 1) { start -= 1 }
        while end < NSMaxRange(container), !edges.contains(end), !isSpace(end) { end += 1 }
        return NSRange(location: start, length: end - start)
    }
    /// Text that touches the end of an address or hashtag would become part of it.
    private func skippingWord(_ range: NSRange) -> NSRange? {
        var start = range.location
        while start < NSMaxRange(range), !isSpace(start) { start += 1 }
        return start < NSMaxRange(range) ? NSRange(location: start, length: NSMaxRange(range) - start) : nil
    }
    private static func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        inner.location >= outer.location && NSMaxRange(inner) <= NSMaxRange(outer)
    }
    /// A backslash at the end would escape the closing mark.
    private func canClose(_ piece: NSRange) -> Bool { source.character(at: NSMaxRange(piece) - 1) != 0x5C }

    private func emphasisPieces(_ selection: NSRange) -> [NSRange] {
        var pieces: [NSRange] = []
        func inside(_ container: NSRange, _ candidates: [Span]) -> [Span] { candidates.filter { Self.contains(container, $0.outer) } }
        func walk(_ container: NSRange, _ spans: [Span]) {
            guard let selected = trimmed(NSIntersectionRange(container, selection)) else { return }
            let edges = Set(spans.flatMap { [$0.outer.location, $0.content.location, NSMaxRange($0.content), NSMaxRange($0.outer)] })
            let words = widened(selected, in: container, stoppingAt: edges)
            func covered(_ span: Span) -> Bool {
                Self.contains(words, span.content) || spans.contains { $0.outer == span.content && covered($0) }
            }
            let touched = spans.filter { span in
                NSIntersectionRange(span.outer, words).length > 0 && !spans.contains { Self.contains($0.content, span.outer) }
            }.sorted { $0.outer.location < $1.outer.location }
            let entered = touched.filter { span in
                span.style == style || !covered(span) || words == span.outer && Self.contains(selection, span.outer)
                    || spans.contains { $0.style == style && Self.contains(span.content, $0.outer) }
            }
            func add(from start: Int, to end: Int) {
                guard start < end, var piece = trimmed(NSRange(location: start, length: end - start)) else { return }
                let whole = touched.filter { span in
                    NSIntersectionRange(span.outer, piece).length > 0 && !entered.contains { $0.outer == span.outer }
                }
                for span in whole { piece = NSUnionRange(piece, span.outer) }
                pieces += splittingLinks(piece, hasSpans: !whole.isEmpty).filter(canClose)
            }
            var cursor = words.location
            for span in entered {
                add(from: cursor, to: span.outer.location)
                if span.style != style { walk(span.content, inside(span.content, spans)) }
                cursor = max(cursor, NSMaxRange(span.outer))
            }
            add(from: cursor, to: NSMaxRange(words))
        }
        for segment in draft.segments {
            guard NSIntersectionRange(segment, selection).length > 0,
                  let container = draft.openEnds.contains(segment.location) ? skippingWord(segment) : segment else { continue }
            walk(container, inside(container, spans))
        }
        return pieces
    }

    /// An address without "https://" cannot contain an escaped character, so it stays outside the style.
    private func splittingLinks(_ piece: NSRange, hasSpans: Bool) -> [NSRange] {
        let value = source.substring(with: piece)
        guard value.contains(marker), value.contains(".") else { return [piece] }
        let links = ChatMessageLinks.detectedWebLinks(in: value).map(\.range).filter { (value as NSString).substring(with: $0).contains(marker) }
        guard !links.isEmpty else { return [piece] }
        guard !hasSpans else { return [] }
        var result: [NSRange] = [], cursor = piece.location
        for link in links {
            let word = widened(NSRange(location: piece.location + link.location, length: link.length), in: piece)
            if cursor < word.location, let part = trimmed(NSRange(location: cursor, length: word.location - cursor)) { result.append(part) }
            cursor = max(cursor, NSMaxRange(word))
        }
        if cursor < NSMaxRange(piece), let part = trimmed(NSRange(location: cursor, length: NSMaxRange(piece) - cursor)) { result.append(part) }
        return result
    }

    /// Code shows its source, so it takes in other styles and links whole. Existing code and people's names stay outside it.
    private func codePieces(_ selection: NSRange) -> [NSRange] {
        let atoms = (spans.filter { $0.style == .code }.map(\.outer) + draft.people).sorted { $0.location < $1.location }
        let units = spans.filter { $0.style != .code && $0.style != .codeBlock }.map(\.outer) + draft.inlineTokens
        var pieces: [NSRange] = []
        for line in draft.lines where NSIntersectionRange(line, selection).length > 0 {
            var gaps: [NSRange] = [], cursor = line.location, afterAtom = false
            func close(at end: Int) {
                guard cursor < end else { return }
                let gap = NSRange(location: cursor, length: end - cursor)
                if let gap = afterAtom ? skippingWord(gap) : gap { gaps.append(gap) }
            }
            for atom in atoms where Self.contains(line, atom) && atom.location >= cursor {
                close(at: atom.location)
                cursor = NSMaxRange(atom); afterAtom = true
            }
            close(at: NSMaxRange(line))
            for gap in gaps {
                guard var piece = trimmed(NSIntersectionRange(gap, selection)) else { continue }
                while true {
                    var next = widened(piece, in: gap)
                    for unit in units where NSIntersectionRange(unit, next).length > 0 && Self.contains(gap, unit) { next = NSUnionRange(next, unit) }
                    if next == piece { break }
                    piece = next
                }
                if canClose(piece) { pieces.append(piece) }
            }
        }
        return pieces
    }

    // MARK: Edits

    private struct Edit {
        let location: Int
        var removed = 0
        var inserted = ""
        var isEscape = false
        var closes = false
    }
    private func applying(_ edits: [Edit]) -> String {
        let result = NSMutableString(string: text)
        for edit in edits.reversed() { result.replaceCharacters(in: NSRange(location: edit.location, length: edit.removed), with: edit.inserted) }
        return result as String
    }

    /// Edits in text order: opening mark, escapes, closing mark.
    private func adding(_ pieces: [NSRange], selection: NSRange, inside: Bool) -> ChatComposerEdit.Result? {
        let mark = marker.utf16.first!
        var edits: [Edit] = [], expected: [NSRange] = [], shift = 0
        for piece in pieces.sorted(by: { $0.location < $1.location }) {
            edits.append(.init(location: piece.location, inserted: marker))
            var escapes = 0
            for offset in piece.location..<NSMaxRange(piece) where source.character(at: offset) == mark
                && (offset == piece.location || source.character(at: offset - 1) != 0x5C) {
                edits.append(.init(location: offset, inserted: "\\", isEscape: true)); escapes += 1
            }
            edits.append(.init(location: NSMaxRange(piece), inserted: marker, closes: true))
            expected.append(NSRange(location: piece.location + shift, length: piece.length + escapes + 2))
            shift += escapes + 2
        }
        let result = applying(edits)
        let start = selection.location, end = NSMaxRange(selection)
        // One styled stretch leaves its words selected. Several keep their marks selected as well.
        let newStart = start + edits.filter { inside ? $0.location <= start : $0.location < start }.reduce(0) { $0 + $1.inserted.utf16.count }
        let newEnd = selection.length == 0 ? newStart
            : end + edits.filter { $0.location < end || !inside && $0.closes && $0.location == end }.reduce(0) { $0 + $1.inserted.utf16.count }
        let selected = NSRange(location: newStart, length: newEnd - newStart)
        let parsed = ChatComposerFormatContext.parse(result)
        guard ChatComposerEdit.validRange(selected, in: result) != nil,
              expected.allSatisfy({ range in parsed.spans.contains { $0.style == style && $0.outer == range } }),
              style == .code ? Self.kinds(result) == Self.kinds(text) : Self.words(result) == Self.words(text) else { return nil }
        return .init(text: result, selection: selected)
    }

    private func removing(_ styled: [Span], selection: NSRange) -> ChatComposerEdit.Result {
        let mark = marker.utf16.first!
        var marks: [Edit] = [], escapes: [Edit] = []
        for span in styled {
            marks.append(.init(location: span.outer.location, removed: 1))
            marks.append(.init(location: NSMaxRange(span.outer) - 1, removed: 1))
            for offset in span.content.location..<NSMaxRange(span.content) where offset > span.content.location
                && source.character(at: offset) == mark && source.character(at: offset - 1) == 0x5C
                && (offset < 2 || source.character(at: offset - 2) != 0x5C) { // Two backslashes were typed, not added here.
                escapes.append(.init(location: offset - 1, removed: 1, isEscape: true))
            }
        }
        marks.sort { $0.location < $1.location }
        var edits = marks, result = applying(marks)
        if !escapes.isEmpty {
            // An escape stays where the character alone would start another style.
            let all = (marks + escapes).sorted { $0.location < $1.location }, bare = applying(all)
            if Self.styles(bare) == Self.styles(result), Self.kinds(bare) == Self.kinds(result) { edits = all; result = bare }
        }
        func mapped(_ position: Int) -> Int { position - edits.filter { $0.location < position }.count }
        let start = mapped(selection.location)
        return .init(text: result, selection: NSRange(location: start, length: mapped(NSMaxRange(selection)) - start))
    }

    /// Inside a word the button styles that word. Elsewhere it makes an empty pair of marks to type in.
    private func atCaret(_ caret: Int) -> ChatComposerEdit.Result? {
        func isInside(_ range: NSRange) -> Bool { range.location < caret && caret < NSMaxRange(range) }
        guard !(draft.inlineTokens + draft.separators).contains(where: isInside),
              !draft.spans.contains(where: { $0.style == .codeBlock && $0.outer.location <= caret && caret <= NSMaxRange($0.outer) }) else { return nil }
        let empty = draft.spans.filter { $0.content.length == 0 && $0.content.location == caret }.map(\.outer).max { $0.length < $1.length }
        if var pair = empty {
            guard style != .code else { return nil }
            while let outer = draft.spans.first(where: { $0.content == pair })?.outer { pair = outer }
            let edits = [Edit(location: pair.location, inserted: marker), Edit(location: NSMaxRange(pair), inserted: marker)]
            return .init(text: applying(edits), selection: NSRange(location: caret + 1, length: 0))
        }
        let edges = Set(draft.spans.flatMap { [$0.outer.location, $0.content.location, NSMaxRange($0.content), NSMaxRange($0.outer)] }
            + (draft.inlineTokens + draft.separators).flatMap { [$0.location, NSMaxRange($0)] })
        if caret > 0, caret < source.length, !edges.contains(caret), !isSpace(caret - 1), !isSpace(caret) {
            let pieces = plan(source.rangeOfComposedCharacterSequence(at: caret)).pieces
            return pieces.count == 1 ? adding(pieces, selection: NSRange(location: caret, length: 0), inside: true) : nil
        }
        // Code would end an emphasis around it.
        if style == .code, draft.spans.contains(where: { $0.style != .code && $0.contains(NSRange(location: caret, length: 0)) }) { return nil }
        let glued = Set(draft.people.map(NSMaxRange)).union(draft.openEnds)
        let openings = Set(draft.separators.map(NSMaxRange) + (style == .code ? [] : draft.spans.map { $0.content.location } + draft.inlineTokens.map(NSMaxRange))).subtracting(glued)
        let closings = Set(draft.spans.map { NSMaxRange($0.content) } + draft.inlineTokens.map(\.location))
        let before = caret > 0 && !isSpace(caret - 1) && !openings.contains(caret) ? " " : ""
        let after = caret < source.length && !isSpace(caret) && !closings.contains(caret) ? " " : ""
        return .init(text: applying([.init(location: caret, inserted: before + marker + marker + after)]),
                     selection: NSRange(location: caret + before.utf16.count + 1, length: 0))
    }

    // MARK: What the reader shows

    private struct Shown: Equatable { let kind: ChatMessageFormatting.Block.Kind; let text: AttributedString }
    private static func styles(_ text: String) -> [ChatComposerEdit.Style] {
        ChatComposerFormatContext.parse(text).spans.filter { $0.content.length > 0 }.map(\.style)
    }
    private static func rendered(_ text: String) -> [Shown] {
        func shown(_ block: ChatMessageFormatting.Block) -> [Shown] {
            if let children = block.children { return [Shown(kind: block.kind, text: AttributedString())] + children.flatMap(shown) }
            return [Shown(kind: block.kind, text: block.kind == .code ? AttributedString(block.text) : ChatMessageFormatting.inline(block.text, hashtagLinks: false))]
        }
        return ChatMessageFormatting.blocks(text).flatMap(shown)
    }
    private static func kinds(_ text: String) -> [ChatMessageFormatting.Block.Kind] { rendered(text).map(\.kind) }
    private static func words(_ text: String) -> [String] {
        rendered(text).map { shown in
            ([String(shown.text.characters)] + shown.text.runs[\.link].compactMap { $0.0?.absoluteString }).joined(separator: "\n") + "\n\(shown.kind)"
        }
    }
}
