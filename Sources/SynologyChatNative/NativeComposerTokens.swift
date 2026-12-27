import AppKit
import SwiftUI

/// The draft binding stores Synology's source text. Only intact, attributed
/// names and glyphs in the editor round-trip as their original tokens.
struct NativeComposerTokens {
    static let attribute = NSAttributedString.Key("SynologyChatComposerToken")
    static let literalMention = NSAttributedString.Key("SynologyChatLiteralMention")
    static var mentionBackground: NSColor { NSColor(NativeChatColors.accent).withAlphaComponent(0.20) }
    private static let pattern = try! NSRegularExpression(pattern: #":([A-Za-z0-9_+\-]+):"#)
    private static let mentionPattern = try! NSRegularExpression(pattern: #"(?<!\S)@u:([1-9][0-9]*)(?!\S)"#)

    static func glyph(_ kind: ChatReactionKind, shortcode: String,
                      attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        var attributes = attributes
        attributes[attribute] = shortcode
        return NSAttributedString(string: kind.emoji, attributes: attributes)
    }

    static func display(_ source: String, attributes: [NSAttributedString.Key: Any],
                        preserving previousDisplay: NSAttributedString? = nil,
                        replacing replacedSource: NSRange? = nil, excludingMentionSelection: NSRange? = nil,
                        mentionNames: [Int64: String] = [:]) -> NSAttributedString {
        let text = source as NSString
        let result = NSMutableAttributedString(string: source, attributes: attributes)
        guard source.contains(":") else { return result }
        // A dismissed shortcode stays literal as other parts of this draft are edited.
        let previous = previousDisplay.map(Self.init)
        let old = (previous?.source ?? "") as NSString
        var prefix = 0, suffix = 0
        if let replacedSource {
            prefix = replacedSource.location
            suffix = old.length - NSMaxRange(replacedSource)
        } else {
            let shared = min(old.length, text.length)
            while prefix < shared, old.character(at: prefix) == text.character(at: prefix) { prefix += 1 }
            while suffix < shared - prefix,
                  old.character(at: old.length - suffix - 1) == text.character(at: text.length - suffix - 1) { suffix += 1 }
        }
        var context = ChatMentionCompletion.EmojiContext(source[...])
        var oldContext = ChatMentionCompletion.EmojiContext((previous?.source ?? "")[...])
        var displayDelta = 0
        for match in pattern.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            let name = text.substring(with: match.range(at: 1))
            guard let kind = ChatReactionKind(rawValue: name.lowercased()),
                  let start = Range(match.range, in: source)?.lowerBound,
                  context.allowsEmoji(at: start) else { continue }
            let shortcode = text.substring(with: match.range)
            if let previous, let previousDisplay,
               NSMaxRange(match.range) <= prefix || match.range.location >= text.length - suffix {
                let shift = NSMaxRange(match.range) <= prefix ? 0 : old.length - text.length
                let oldRange = NSRange(location: match.range.location + shift, length: match.range.length)
                let oldText = (previousDisplay.string as NSString).substring(with: previous.displayRange(oldRange))
                // Keep a deliberately literal name. A name that was literal only
                // because it was inside code can become a glyph in ordinary text.
                if oldText == shortcode, let oldStart = Range(oldRange, in: previous.source)?.lowerBound,
                   oldContext.allowsEmoji(at: oldStart) { continue }
            }
            let marked = glyph(kind, shortcode: shortcode, attributes: attributes)
            result.replaceCharacters(in: NSRange(location: match.range.location + displayDelta, length: match.range.length), with: marked)
            displayDelta += marked.length - match.range.length
        }
        guard !mentionNames.isEmpty, source.contains("@u:") else { return result }
        if let previous, let previousDisplay {
            let projection = Self(result)
            for token in previous.tokens.reversed() where token.isMention {
                if let selection = excludingMentionSelection, NSIntersectionRange(token.display, selection).length > 0 { continue }
                let unchangedPrefix = NSMaxRange(token.source) <= prefix
                guard unchangedPrefix || token.source.location >= old.length - suffix,
                      let tag = previousDisplay.attribute(attribute, at: token.display.location, effectiveRange: nil) as? [String: String],
                      tag["accountName"] != nil else { continue }
                let offset = unchangedPrefix ? 0 : text.length - old.length
                let range = NSRange(location: token.source.location + offset, length: token.source.length)
                guard mentionPattern.firstMatch(in: source, options: [.withTransparentBounds, .withoutAnchoringBounds],
                                                range: range)?.range == range else { continue }
                result.replaceCharacters(in: projection.displayRange(range), with: previousDisplay.attributedSubstring(from: token.display))
            }
        }
        return Self(result).updatingMentions(in: result, names: mentionNames, attributes: attributes) ?? result
    }

    let source: String
    private struct Token {
        let display: NSRange
        let source: NSRange
        let isMention: Bool
    }
    private let tokens: [Token]
    private let brokenMentionRanges: [NSRange]

    private static func atWordBoundary(_ text: NSString, _ offset: Int) -> Bool {
        guard offset >= 0, offset < text.length else { return true }
        guard let scalar = Unicode.Scalar(text.character(at: offset)) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    init(_ display: NSAttributedString) {
        let text = display.string as NSString
        var source = ""
        var tokens: [Token] = []
        var broken: [NSRange] = []
        var cursor = 0
        var difference = 0
        display.enumerateAttribute(Self.attribute, in: NSRange(location: 0, length: display.length)) { value, range, _ in
            let original: String, label: String, isMention: Bool
            if let mention = value as? [String: String], let wire = mention["source"], let name = mention["label"] {
                original = wire; label = name; isMention = true
            } else if let shortcode = value as? String, shortcode.first == ":", shortcode.last == ":",
                      let kind = ChatReactionKind(rawValue: String(shortcode.dropFirst().dropLast()).lowercased()) {
                original = shortcode; label = kind.emoji; isMention = false
            } else { return }
            // Editing part of a name breaks its identity. Only decode complete
            // spellings, including adjacent identical glyphs in one attribute run.
            let width = label.utf16.count
            guard width > 0 else { return }
            var position = range.location
            while position + width <= NSMaxRange(range) {
                let glyphRange = NSRange(location: position, length: width)
                guard text.substring(with: glyphRange).utf16.elementsEqual(label.utf16) else { break }
                if isMention, !(Self.atWordBoundary(text, position - 1) && Self.atWordBoundary(text, NSMaxRange(glyphRange))) { break }
                source += text.substring(with: NSRange(location: cursor, length: position - cursor)) + original
                let storedRange = NSRange(location: position + difference, length: original.utf16.count)
                tokens.append(Token(display: glyphRange, source: storedRange, isMention: isMention))
                difference += storedRange.length - width
                position += width
                cursor = position
            }
            if isMention, position < NSMaxRange(range) {
                broken.append(NSRange(location: position, length: NSMaxRange(range) - position))
            }
        }
        self.source = tokens.isEmpty ? display.string : source + text.substring(from: cursor)
        self.tokens = tokens
        self.brokenMentionRanges = broken
    }

    func updatingMentions(in display: NSAttributedString, names: [Int64: String],
                          attributes: [NSAttributedString.Key: Any], typingAt caret: Int? = nil) -> NSAttributedString? {
        guard !brokenMentionRanges.isEmpty || source.contains("@u:") else { return nil }
        let text = source as NSString
        var existing = Dictionary(uniqueKeysWithValues: tokens.filter(\.isMention).map { ($0.source, $0.display) })
        var edits: [(NSRange, NSAttributedString)] = []
        var context = ChatMentionCompletion.MentionContext(source)
        let fullRange = NSRange(location: 0, length: text.length)
        for match in Self.mentionPattern.matches(in: source, range: fullRange) {
            guard let id = Int64(text.substring(with: match.range(at: 1))), let name = names[id], !name.isEmpty,
                  let start = Range(match.range, in: source)?.lowerBound,
                  context.allowsMention(at: start, offset: match.range.location) else { continue }
            // A person can type @u:200 when @u:20 is also in the directory.
            // Complete the raw ID once the insertion point has left its digits.
            if existing[match.range] == nil, let caret,
               match.range.location < caret && caret <= NSMaxRange(match.range) { continue }
            let label = "@" + name
            let tagged = existing.removeValue(forKey: match.range)
            let visible = tagged ?? displayRange(match.range)
            if tagged != nil,
               let current = display.attribute(Self.attribute, at: visible.location, effectiveRange: nil) as? [String: String],
               current["accountName"]?.utf8.elementsEqual(name.utf8) == true { continue }
            let wire = text.substring(with: match.range)
            let tag = ["source": wire, "label": label]
            if display.attribute(Self.attribute, at: visible.location, effectiveRange: nil) as? [String:String] == tag,
               (display.string as NSString).substring(with: visible).utf8.elementsEqual(label.utf8) { continue }
            var marked = attributes
            marked[Self.attribute] = tag
            marked[.backgroundColor] = Self.mentionBackground
            edits.append((visible, NSAttributedString(string: label, attributes: marked)))
        }
        for (original, visible) in existing {
            edits.append((visible, NSAttributedString(string: text.substring(with: original), attributes: attributes)))
        }
        guard !edits.isEmpty || !brokenMentionRanges.isEmpty else { return nil }
        let result = NSMutableAttributedString(attributedString: display)
        for range in brokenMentionRanges {
            result.removeAttribute(Self.attribute, range: range)
            result.removeAttribute(.backgroundColor, range: range)
        }
        for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            result.replaceCharacters(in: range, with: replacement)
        }
        return result
    }

    func markingTypedMentions(_ matches: [ChatExactMentions.TypedMention], in display: NSAttributedString,
                              names: [Int64: String]) -> NSAttributedString? {
        var result: NSMutableAttributedString?
        for match in matches {
            guard let id = Int64(match.wire.dropFirst(3)), let name = names[id] else { continue }
            let visible = displayRange(match.range)
            let label = (display.string as NSString).substring(with: visible)
            if result == nil { result = NSMutableAttributedString(attributedString: display) }
            result?.addAttributes([Self.attribute: ["source": match.wire, "label": label, "accountName": name],
                                   .backgroundColor: Self.mentionBackground], range: visible)
        }
        return result
    }

    func mentionCount(in source: NSRange) -> Int {
        tokens.filter { $0.isMention && $0.source.location >= source.location && NSMaxRange($0.source) <= NSMaxRange(source) }.count
    }

    /// ":Smile:" is shown as an emoji here, but other apps know only ":smile:".
    static func usingKnownSpelling(_ display: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: display)
        display.enumerateAttribute(attribute, in: NSRange(location: 0, length: display.length)) { value, range, _ in
            if let shortcode = value as? String, shortcode != shortcode.lowercased() { result.addAttribute(attribute, value: shortcode.lowercased(), range: range) }
        }
        return result
    }

    func cutsMention(_ range: NSRange) -> Bool {
        func inside(_ position: Int, _ token: Token) -> Bool {
            token.display.location < position && position < NSMaxRange(token.display)
        }
        return tokens.contains { $0.isMention && (inside(range.location, $0) || inside(NSMaxRange(range), $0)) }
    }

    func literalMentionRanges(in display: NSAttributedString) -> [NSRange] {
        var spans: [NSRange] = []
        let visible = display.string as NSString
        display.enumerateAttribute(Self.literalMention, in: NSRange(location: 0, length: display.length)) { value, range, _ in
            guard let label = value as? String, Self.atWordBoundary(visible, range.location - 1),
                  Self.atWordBoundary(visible, NSMaxRange(range)), visible.substring(with: range).utf8.elementsEqual(label.utf8) else { return }
            spans.append(sourceRange(range))
        }
        return spans
    }

    /// The official editor reparses the two text-node fragments on either side
    /// of a paste. In the native field, a line break or projected token ends a run.
    func pasteContext(_ inserted: NSRange, literalMentions: [NSRange]) -> NSRange {
        let text = source as NSString
        let end = NSMaxRange(inserted)
        var start = text.lineRange(for: NSRange(location: inserted.location, length: 0)).location
        var limit = NSMaxRange(text.lineRange(for: NSRange(location: end, length: 0)))
        for token in tokens {
            if NSMaxRange(token.source) <= inserted.location { start = max(start, NSMaxRange(token.source)) }
            if token.source.location >= end { limit = min(limit, token.source.location); break }
        }
        for span in literalMentions {
            if NSMaxRange(span) <= inserted.location { start = max(start, NSMaxRange(span)) }
            if span.location >= end { limit = min(limit, span.location) }
        }
        return NSRange(location: start, length: limit - start)
    }

    /// AppKit has already applied a user edit. Only names in the unchanged
    /// suffix can have acquired a different context without being edited.
    func reflow(in display: NSAttributedString, previousSource: String, suffixLength: Int,
                attributes: [NSAttributedString.Key: Any]) -> NSAttributedString? {
        let length = source.utf16.count
        guard suffixLength > 0, suffixLength <= length else { return nil }
        let suffixStart = length - suffixLength
        let shift = previousSource.utf16.count - length
        var context = ChatMentionCompletion.EmojiContext(source[...])
        var oldContext = ChatMentionCompletion.EmojiContext(previousSource[...])
        var result: NSMutableAttributedString?
        var displayDelta = 0
        for match in Self.pattern.matches(in: source, range: NSRange(location: 0, length: length)) where match.range.location >= suffixStart {
            let oldRange = NSRange(location: match.range.location + shift, length: match.range.length)
            guard let current = Range(match.range, in: source), let old = Range(oldRange, in: previousSource),
                  source[current].utf8.elementsEqual(previousSource[old].utf8) else { continue }
            let allowed = context.allowsEmoji(at: current.lowerBound)
            guard allowed != oldContext.allowsEmoji(at: old.lowerBound) else { continue }
            let visible = displayRange(match.range)
            let name = String(source[current])
            guard visible.length > 0, let kind = ChatReactionKind(rawValue: String(name.dropFirst().dropLast()).lowercased()) else { continue }
            let isGlyph = display.attribute(Self.attribute, at: visible.location, effectiveRange: nil) != nil
            let existing = (display.string as NSString).substring(with: visible)
            guard isGlyph != allowed, existing.utf8.elementsEqual((isGlyph ? kind.emoji : name).utf8) else { continue }
            if result == nil { result = NSMutableAttributedString(attributedString: display) }
            let replacement = allowed ? Self.glyph(kind, shortcode: name, attributes: attributes)
                : NSAttributedString(string: name, attributes: attributes)
            result?.replaceCharacters(in: NSRange(location: visible.location + displayDelta, length: visible.length), with: replacement)
            displayDelta += replacement.length - visible.length
        }
        return result
    }

    func sourceRange(_ display: NSRange) -> NSRange { map(display, from: \.display, to: \.source) }
    func displayRange(_ source: NSRange) -> NSRange { map(source, from: \.source, to: \.display) }

    func hasShortcode(after displayRange: NSRange) -> Bool {
        let text = source as NSString
        let end = NSMaxRange(sourceRange(displayRange))
        guard end < text.length else { return false }
        let suffix = NSRange(location: end, length: text.length - end)
        var found = false
        Self.pattern.enumerateMatches(in: source, range: suffix) { match, _, stop in
            guard let match, ChatReactionKind(rawValue: text.substring(with: match.range(at: 1)).lowercased()) != nil else { return }
            found = true
            stop.pointee = true
        }
        return found
    }

    private func map(_ range: NSRange, from: KeyPath<Token, NSRange>, to: KeyPath<Token, NSRange>) -> NSRange {
        guard range.location != NSNotFound, !tokens.isEmpty else { return range }
        func boundary(_ offset: Int, trailing: Bool) -> Int {
            var difference = 0
            for token in tokens {
                let old = token[keyPath: from], new = token[keyPath: to]
                if offset <= old.location { break }
                if offset < NSMaxRange(old) { return trailing ? NSMaxRange(new) : new.location }
                difference = NSMaxRange(new) - NSMaxRange(old)
            }
            return offset + difference
        }
        let start = boundary(range.location, trailing: range.length == 0)
        return NSRange(location: start, length: boundary(NSMaxRange(range), trailing: true) - start)
    }
}
