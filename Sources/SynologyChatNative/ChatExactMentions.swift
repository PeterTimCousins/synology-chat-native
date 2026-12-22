import Foundation

/// Synology matches a complete word against both account names. Two
/// spellings belonging to the same person still identify just one account.
struct ChatExactMentions {
    private struct Person {
        let id: Int64
        let username: String
        let needsMembership: Bool
    }
    private var multiwordUsernames: [Data: [String]] = [:]
    private var aliases: [Data: [Person]] = [:]
    private static let word = try! NSRegularExpression(pattern: #"(?<![^ \n])@([^\s@#/]+)(?![^ \n])"#)

    init(_ users: [ChatUser] = []) {
        for user in users where ChatMentionChoice.eligible(user, isMember: true) {
            let username = user.username.flatMap { $0.isEmpty ? nil : $0 } ?? user.nickname
            let person = Person(id: user.user_id, username: username, needsMembership: user.human_type == nil)
            if let space = username.firstIndex(of: " "), space != username.startIndex {
                multiwordUsernames[Self.key(String(username[..<space])), default: []].append(username)
            }
            let names = [username, user.nickname, "u:\(user.user_id)"]
            for key in Set(names.filter { !$0.isEmpty }.map(Self.key)) {
                aliases[key, default: []].append(person)
            }
        }
    }

    // JavaScript compares lowercase code units. Swift String equality also
    // equates canonically equivalent spellings, which can name different users.
    private static func key(_ name: String) -> Data { Data(ChatSearchMatch.lowercase(name).utf8) }

    private func replacement(for name: String, channel: ChatChannel, memberIDs: Set<Int64>?, allowsGroups: Bool) -> String? {
        let lower = ChatSearchMatch.lowercase(name)
        var match: String?
        if allowsGroups, lower == "channel" || lower == "here" { match = "@" + lower }
        for person in aliases[Data(lower.utf8)] ?? [] {
            if person.needsMembership && memberIDs?.contains(person.id) != true { continue }
            if channel.encrypted && person.username.isEmpty { continue }
            guard match == nil else { return nil }
            match = channel.encrypted ? "@" + person.username : "@u:\(person.id)"
        }
        return match
    }

    /// Encrypted people and ordinary broadcast mentions carry their visible text
    /// on the wire. Painting them must never replace the draft or move its caret.
    func literalHighlights(in source: String, channel: ChatChannel, memberIDs: Set<Int64>?,
                           allowsMultiword: (NSRange, String) -> Bool) -> [NSRange] {
        guard source.contains("@"), channel.is_joined != false, channel.is_closed != true else { return [] }
        let groups = ChatMentionChoice.allowsGroups(in: channel, memberCount: memberIDs?.count ?? channel.total_member_count)
        guard channel.encrypted || groups else { return [] }
        let text = source as NSString
        var context = ChatMentionCompletion.MentionContext(source)
        var ranges: [NSRange] = []
        for word in Self.word.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            if let previous = ranges.last, word.range.location < NSMaxRange(previous) { continue }
            let name = text.substring(with: word.range(at: 1))
            let lower = ChatSearchMatch.lowercase(name)
            guard channel.encrypted || lower == "here" || lower == "channel",
                  let start = Range(word.range, in: source)?.lowerBound,
                  context.allowsMention(at: start, offset: word.range.location) else { continue }
            // Picking a multiword username or pasting its shorter alias creates
            // one node. Typing ordinary words after @name does not create one.
            if channel.encrypted, let candidates = multiwordUsernames[Data(lower.utf8)] {
                var longest: NSRange?
                for username in candidates {
                    let label = "@" + username
                    let range = NSRange(location: word.range.location, length: label.utf16.count)
                    let end = NSMaxRange(range)
                    guard end <= text.length, end == text.length || text.character(at: end) == 32 || text.character(at: end) == 10,
                          text.substring(with: range).utf8.elementsEqual(label.utf8),
                          allowsMultiword(range, label),
                          replacement(for: username, channel: channel, memberIDs: memberIDs, allowsGroups: false) != nil else { continue }
                    if range.length > (longest?.length ?? 0) { longest = range }
                }
                if let longest { ranges.append(longest); continue }
            }
            guard let wire = replacement(for: name, channel: channel, memberIDs: memberIDs, allowsGroups: groups),
                  channel.encrypted || wire == "@" + lower else { continue }
            ranges.append(word.range)
        }
        return ranges
    }

    struct TypedMention {
        let range: NSRange
        let wire: String
    }

    /// Key input may finish a word at either side of the insertion point.
    /// Group and encrypted mentions already serialize as the spelling typed.
    func typed(in source: String, at caret: Int, channel: ChatChannel, memberIDs: Set<Int64>?) -> [TypedMention] {
        guard !channel.encrypted, channel.is_joined != false, channel.is_closed != true else { return [] }
        let text = source as NSString
        guard caret >= 0, caret <= text.length else { return [] }
        func separator(_ position: Int) -> Bool {
            let unit = text.character(at: position)
            return unit == 32 || unit == 10
        }
        var start = caret, end = caret
        while start > 0, !separator(start - 1) { start -= 1 }
        while end < text.length, !separator(end) { end += 1 }
        // Synology rechecks the neighbouring words in the same text node.
        if start > 0, text.character(at: start - 1) == 32 {
            start -= 1
            while start > 0, !separator(start - 1) { start -= 1 }
        }
        if end < text.length, text.character(at: end) == 32 {
            // The next word belongs to this check only when a space closes it.
            var next = end + 1
            while next < text.length, !separator(next) { next += 1 }
            if next < text.length, text.character(at: next) == 32 { end = next }
        }
        let range = NSRange(location: start, length: end - start)
        guard text.range(of: "@", options: .literal, range: range).location != NSNotFound else { return [] }
        let allowsGroups = ChatMentionChoice.allowsGroups(in: channel, memberCount: memberIDs?.count ?? channel.total_member_count)
        var context = ChatMentionCompletion.MentionContext(source)
        return Self.word.matches(in: source, options: [.withTransparentBounds, .withoutAnchoringBounds], range: range).compactMap { word in
            let label = text.substring(with: word.range)
            guard let wire = replacement(for: text.substring(with: word.range(at: 1)), channel: channel,
                                         memberIDs: memberIDs, allowsGroups: allowsGroups),
                  wire.hasPrefix("@u:"), wire != label,
                  let start = Range(word.range, in: source)?.lowerBound,
                  context.allowsMention(at: start, offset: word.range.location) else { return nil }
            return TypedMention(range: word.range, wire: wire)
        }
    }

    struct PastedMentions {
        let text: String
        let selection: NSRange
        let multiwordRanges: Set<NSRange>
    }

    func resolve(in source: String, contextRange: NSRange, caret: Int, channel: ChatChannel, memberIDs: Set<Int64>?) -> PastedMentions? {
        let text = source as NSString
        guard channel.is_joined != false, channel.is_closed != true, contextRange.location >= 0, contextRange.length > 0,
              contextRange.location <= text.length, contextRange.length <= text.length - contextRange.location else { return nil }
        let allowsGroups = ChatMentionChoice.allowsGroups(in: channel, memberCount: memberIDs?.count ?? channel.total_member_count)
        var context = ChatMentionCompletion.MentionContext(source)
        var multiwordRanges: Set<NSRange> = []
        var result = "", previous = source.startIndex, mappedCaret = caret, offset = 0
        for word in Self.word.matches(in: source, options: [.withTransparentBounds, .withoutAnchoringBounds], range: contextRange) {
            guard let range = Range(word.range, in: source),
                  let replacement = replacement(for: text.substring(with: word.range(at: 1)), channel: channel,
                                                memberIDs: memberIDs, allowsGroups: allowsGroups),
                  !source[range].utf8.elementsEqual(replacement.utf8), context.allowsMention(at: range.lowerBound, offset: word.range.location) else { continue }
            if channel.encrypted, replacement.contains(" ") {
                multiwordRanges.insert(NSRange(location: word.range.location + offset, length: replacement.utf16.count))
            }
            result += source[previous..<range.lowerBound] + replacement
            previous = range.upperBound
            offset += replacement.utf16.count - word.range.length
            if word.range.location < caret { mappedCaret = max(caret, NSMaxRange(word.range)) + offset }
        }
        guard previous != source.startIndex else { return nil }
        result += source[previous...]
        return .init(text: result, selection: NSRange(location: mappedCaret, length: 0), multiwordRanges: multiwordRanges)
    }
}
