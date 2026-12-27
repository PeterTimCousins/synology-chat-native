import Foundation

enum ChatMentionCompletion {
    struct Trigger: Equatable { let range: NSRange; let query: String; let marker: Character }
    private static func mentionCharacter(in text: String, at index: String.Index, caret: String.Index) -> Bool {
        let c = text[index]
        if c == "'" || c == "’" || c == "+" {
            // Keep punctuation inside names such as O'Connor and ops+west, but
            // leave a closing quote beside a completed mention in the draft.
            let next = text.index(after: index)
            guard index > text.startIndex else { return false }
            let left = text[text.index(before: index)]
            guard left.isLetter || left.isNumber else { return false }
            if next == text.endIndex || text[next].isWhitespace { return next == caret }
            return text[next].isLetter || text[next].isNumber
        }
        return !c.isWhitespace && !c.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            && !"@#:;/\\<>[]{}(),!?\"'`*|=+".contains(c)
    }
    static func trigger(text: String, selection: NSRange, marker: Character = "@") -> Trigger? {
        if marker == ":" { return emojiTrigger(text: text, selection: selection) }
        guard marker == "@" || marker == "#" else { return nil }
        let isTag = marker == "#"
        guard selection.length == 0, let caret = ChatComposerEdit.validRange(selection, in: text)?.lowerBound else { return nil }
        func allowed(_ index: String.Index) -> Bool {
            isTag ? ChatHashtags.validInline(String(text[index])) : mentionCharacter(in: text, at: index, caret: caret)
        }
        var start = caret
        var remaining = isTag ? 32 : 64
        while start > text.startIndex {
            let previous = text.index(before: start)
            if text[previous] == marker { start = previous; break }
            remaining -= text[previous..<start].utf16.count
            guard remaining >= 0, allowed(previous) else { return nil }
            start = previous
        }
        guard start < caret, text[start] == marker, start == text.startIndex || text[text.index(before: start)].isWhitespace else { return nil }
        var literal = LiteralContext()
        literal.consume(text[..<start])
        guard !literal.blocked else { return nil }
        let queryStart = text.index(after: start)
        let query = String(text[queryStart..<caret])
        var end = caret
        while end < text.endIndex && allowed(end) { end = text.index(after: end) }
        guard end == text.endIndex || text[end] != ":" else { return nil }
        return .init(range: NSRange(start..<end, in: text), query: query, marker: marker)
    }
    private static func emojiTrigger(text: String, selection: NSRange) -> Trigger? {
        guard selection.length == 0, let caret = ChatComposerEdit.validRange(selection, in: text)?.lowerBound,
              caret > text.startIndex else { return nil }
        func isNameByte(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"): return true
            default: return false
            }
        }
        let closed = text[text.index(before: caret)] == ":"
        let queryEnd = closed ? text.index(before: caret) : caret
        let prefix = text.utf8[..<queryEnd]
        guard let delimiter = prefix.lastIndex(where: { !isNameByte($0) }),
              prefix[delimiter] == UInt8(ascii: ":"), let colon = delimiter.samePosition(in: text) else { return nil }
        let start = text.index(after: colon)
        guard start < queryEnd else { return nil }
        guard allowsEmoji(after: text[..<colon]) else { return nil }
        let query = String(text[start..<queryEnd])
        var end = caret
        if !closed {
            while end < text.endIndex, let byte = text[end].asciiValue, isNameByte(byte) { end = text.index(after: end) }
            if end < text.endIndex, text[end] == ":", !opensEmoji(text[end...]) { end = text.index(after: end) }
        }
        return .init(range: NSRange(colon..<end, in: text), query: query, marker: ":")
    }

    /// The colon of an emoji that follows directly does not close the name in front of it.
    private static func opensEmoji(_ text: Substring) -> Bool {
        let rest = text.dropFirst()
        guard let end = rest.firstIndex(of: ":") else { return false }
        return ChatReactionKind(rawValue: rest[..<end].lowercased()) != nil
    }

    static func allowsEmoji(after before: Substring, completing: Bool = true) -> Bool {
        var cursor = EmojiContext(before)
        return cursor.allowsEmoji(at: before.endIndex, completing: completing)
    }

    /// Shortcode matches visit successive positions, so each intervening stretch
    /// of Markdown only needs to be scanned once.
    struct EmojiContext {
        private let text: Substring
        private var scanned: String.Index
        private var wordStart: String.Index
        private var literal = LiteralContext()

        init(_ text: Substring) {
            self.text = text
            scanned = text.startIndex
            wordStart = text.startIndex
        }

        mutating func allowsEmoji(at index: String.Index, completing: Bool = false) -> Bool {
            let segment = text[scanned..<index]
            literal.consume(segment)
            if let space = segment.lastIndex(where: \.isWhitespace) { wordStart = text.index(after: space) }
            scanned = index
            let word = text[wordStart..<index]
            return !literal.blocked && !word.contains("://") && !word.contains("@") && !word.contains("](")
                && !["http", "https", "mailto", "tel"].contains(word.lowercased())
                && (!completing || word.last?.isNumber != true) && word.last != "\\"
        }
    }

    /// Both stored IDs and pasted names use the editor's literal-text rules.
    struct MentionContext {
        private let text: String
        private let links: [NSTextCheckingResult]
        private var scanned: String.Index
        private var literal = LiteralContext()
        private var linkIndex = 0

        init(_ text: String) {
            self.text = text
            scanned = text.startIndex
            links = text.contains("<") ? ChatMessageLinks.labelledLinks.matches(in: text, range: NSRange(text.startIndex..., in: text)) : []
        }

        mutating func allowsMention(at index: String.Index, offset: Int) -> Bool {
            while linkIndex < links.count, NSMaxRange(links[linkIndex].range) <= offset {
                if let link = Range(links[linkIndex].range, in: text) {
                    literal.consume(text[scanned..<link.lowerBound])
                    // A bracket or backtick in the displayed link label must
                    // not open a Markdown span in text following the link.
                    if literal.blocked { literal.consume(text[link]) } else { literal = LiteralContext(atWordStart: false, quoteMarks: nil) }
                    scanned = link.upperBound
                }
                linkIndex += 1
            }
            if linkIndex < links.count, NSLocationInRange(offset, links[linkIndex].range) { return false }
            literal.consume(text[scanned..<index])
            scanned = index
            return !literal.blocked
        }
    }

    /// Inline code belongs to one line. A fence can span several. Square brackets are ordinary text, as in the reader.
    struct LiteralContext {
        var delimiter: Int?
        var escaped = false
        /// The reader starts inline code only at the start of a word, so the backtick in "it`s" is ordinary text.
        var atWordStart = true
        /// Quote marks since the start of the line, or nil after any other character. The reader takes one ">" off
        /// a line, and ">>>" once for the rest of the message, so the text after them starts a word.
        var quoteMarks: Int? = 0
        var inLongQuote = false
        var blocked: Bool { delimiter != nil }

        mutating func consume(_ text: Substring) {
            var index = text.startIndex
            while index < text.endIndex {
                let c = text[index]
                if c == "`", !escaped {
                    var end = index
                    while end < text.endIndex, text[end] == "`" { end = text.index(after: end) }
                    let count = text.distance(from: index, to: end)
                    if let active = delimiter {
                        if active >= 3 ? count >= active : count == active { delimiter = nil }
                    } else if count >= 3 || atWordStart { delimiter = count }
                    index = end; escaped = false; atWordStart = false; quoteMarks = nil; continue
                }
                if c.isNewline {
                    if let width = delimiter, width < 3 { delimiter = nil }
                }
                atWordStart = c.isWhitespace
                if c.isNewline { quoteMarks = 0 }
                else if c == ">", delimiter == nil, let marks = quoteMarks {
                    quoteMarks = marks + 1
                    atWordStart = marks == 0
                    if marks == 2, !inLongQuote { inLongQuote = true; atWordStart = true; quoteMarks = 0 }
                } else { quoteMarks = nil }
                if c == "\\" { escaped.toggle() } else { escaped = false }
                index = text.index(after: index)
            }
        }
    }

    static func insert(hashtag: String, trigger: Trigger, text: String, selection: NSRange) -> ChatComposerEdit.Result? {
        guard ChatHashtags.validInline(hashtag), self.trigger(text: text, selection: selection, marker: "#") == trigger else { return nil }
        let range = replacement(for: trigger, text: text, selection: selection) { continues($0, any: [hashtag]) }
        return ChatComposerEdit.insert("#" + hashtag, into: text, selection: range, separated: true)
    }
    static func insert(_ choice: ChatMentionChoice, encrypted: Bool, trigger: Trigger, text: String, selection: NSRange) -> ChatComposerEdit.Result? {
        guard self.trigger(text: text, selection: selection) == trigger else { return nil }
        let names: [String]
        if case .person(let user, _) = choice { names = [user.username ?? "", user.nickname] } else { names = [String(choice.id.dropFirst())] }
        let range = replacement(for: trigger, text: text, selection: selection) { continues($0, any: names) }
        if case .person(let user, _) = choice, !encrypted {
            return insert(userID: user.user_id, trigger: trigger, text: text, selection: selection, replacing: range)
        }
        return ChatComposerEdit.insert(choice.text(encrypted: encrypted), into: text, selection: range, separated: true)
    }
    static func insert(userID: Int64, trigger: Trigger, text: String, selection: NSRange, replacing range: NSRange? = nil) -> ChatComposerEdit.Result? {
        guard userID > 0, self.trigger(text: text, selection: selection) == trigger else { return nil }
        return ChatComposerEdit.insert("@u:\(userID)", into: text, selection: range ?? trigger.range, separated: true)
    }
    static func insert(_ emoji: ChatReactionKind, trigger: Trigger, text: String, selection: NSRange) -> ChatComposerEdit.Result {
        let range = replacement(for: trigger, text: text, selection: selection) { word in
            guard word.hasSuffix(":") else { return continues(word, any: [emoji.rawValue]) }
            let name = String(word.dropLast())
            // A colon alone behind the insertion point closes the name being corrected.
            return selection.location == NSMaxRange(trigger.range) - 1 || ChatReactionKind.visibleInlineEmoji(named: name) != nil || continues(name, any: [emoji.rawValue])
        }
        return ChatComposerEdit.insert(":" + emoji.rawValue + ":", into: text, selection: range)
    }

    /// Text after the insertion point is replaced only where it is the rest of the name being typed.
    /// Otherwise it is a word of its own that the name was typed in front of, and stays.
    static func replacement(for trigger: Trigger, text: String, selection: NSRange, continuing isName: (String) -> Bool) -> NSRange {
        let caret = selection.location
        guard caret > trigger.range.location, caret < NSMaxRange(trigger.range) else { return trigger.range }
        let word = (text as NSString).substring(with: NSRange(location: trigger.range.location + 1, length: trigger.range.length - 1))
        return isName(word) ? trigger.range : NSRange(location: trigger.range.location, length: caret - trigger.range.location)
    }
    /// The lists also find a surname or the middle of a name.
    private static func continues(_ word: String, any names: [String]) -> Bool {
        names.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
