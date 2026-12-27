import Foundation
import SwiftUI

/// Foundation detection deliberately stays outside code, mentions and web links.
/// Its language coverage differs from the official client's chrono parser.
enum ChatDateLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
    // NSDataDetector also assigns an hour to a date-only match. Use the
    // matched phrase to distinguish those dates from an actual time of day.
    private static let timeOfDay = #"(?i)(\d{1,2}:\d{2}|\d\s*[ap]\.?\s*m\b|\b(noon|midnight|morning|afternoon|evening|tonight)\b|\bat\s+\d|\bo['’]clock\b)"#
    // "Step 10: 26 files" is not a time. NSDataDetector accepts the space after the colon.
    private static let brokenTime = #"\d(\s+:|:\s+)\d"#
    struct Selection: Identifiable {
        let date: Date
        let allDay: Bool
        let text: String
        var id: String { destination.absoluteString }
        var destination: URL {
            var c = URLComponents(); c.scheme = "synology-chat-calendar"; c.host = "event"
            c.queryItems = [.init(name: "date", value: String(Int64(date.timeIntervalSince1970))), .init(name: "allDay", value: allDay ? "1" : "0"), .init(name: "text", value: text)]
            return c.url!
        }
    }
    static func selection(_ url: URL) -> Selection? {
        guard url.scheme == "synology-chat-calendar", url.host == "event", url.path.isEmpty,
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, q.count == 3,
              q.map(\.name) == ["date", "allDay", "text"], let raw = q[0].value, let seconds = Int64(raw), seconds >= 0, seconds <= 253_402_214_400,
              let allDay = q[1].value, ["0", "1"].contains(allDay), let text = q[2].value, !text.isEmpty, text.utf16.count <= 1000 else { return nil }
        return .init(date: Date(timeIntervalSince1970: Double(seconds)), allDay: allDay == "1", text: text)
    }
    private static let numericDate = #"\b(\d{1,4}/\d{1,2}(/\d{1,4})?|\d{1,4}-\d{1,2}-\d{1,4}|\d{1,2}\.\d{1,2}\.\d{2,4})\b"#
    private static let year = #"\b\d{4}\b|\d{1,2}([/.-])\d{1,2}\1\d{2}\b"#
    private static let monthName = #"(?i)\b(jan|feb|mar|apr|may|jun|jul|aug|sept?|oct|nov|dec)([a-z]*)\b"#
    private static let dayWord = #"(?i)\b(today|tonight|tomorrow|yesterday|this\s+(morning|afternoon|evening))\b"#
    private static let weekday = #"(?i)\b(mon|tues?|wed(nes)?|thu(rs?)?|fri|sat(ur)?|sun)(day)?\b"#
    /// "15 décembre 2030" or "15 de mayo de 2030": the month can have its name in any language.
    private static let completeDate = #"(?i)(?<![\d:.])\d{1,2}(\.|er|º)?\s+(de\s+)?\p{L}+\.?,?\s+(del?\s+)?(19|20)\d{2}\b(?!:)"#
    private static let timeZone = #"(?i)\b(utc|gmt|[ecmp][sd]?t|(ce|ee|we)s?t|bst|ist|jst|kst|msk|sgt|hkt|ak[sd]t|hst|a[ecw][sd]t|nz[sd]t)\b"#
    /// Words around a day or a time that do not move it. With any other word the day is not certain.
    private static let plainWords: Set<String> = ["at", "on", "by", "the", "this", "around", "about", "in", "of", "to", "until", "till", "from", "and", "am", "pm", "a", "p", "m", "o", "clock",
                                                  "noon", "midnight", "morning", "afternoon", "evening", "night", "day", "after", "before"]
    /// Foundation counts "tomorrow" from now, but the writer counted from the day of the message.
    /// Returns nil when the day that was meant is not certain. `sent` on the same day changes nothing.
    static func date(_ found: Date, in label: String, sent: Date?, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard let sent, !calendar.isDate(sent, inSameDayAs: now) else { return found }
        func has(_ pattern: String) -> Bool { label.range(of: pattern, options: .regularExpression) != nil }
        func moved(_ days: Int) -> Date? { calendar.date(byAdding: .day, value: days, to: found) }
        func days(from first: Date, to last: Date) -> Int {
            calendar.dateComponents([.day], from: calendar.startOfDay(for: first), to: calendar.startOfDay(for: last)).day ?? 0
        }
        if has(numericDate) || has(monthName) {
            guard !has(year) else { return found }
            // Without a year, the date nearest to the message was meant.
            return (-1...1).compactMap { calendar.date(byAdding: .year, value: calendar.component(.year, from: sent) - calendar.component(.year, from: found) + $0, to: found) }
                .min { abs($0.timeIntervalSince(sent)) < abs($1.timeIntervalSince(sent)) }
        }
        var rest = label.replacingOccurrences(of: dayWord, with: " ", options: .regularExpression)
            .replacingOccurrences(of: weekday, with: " ", options: .regularExpression)
        if has(timeOfDay) { rest = rest.replacingOccurrences(of: timeZone, with: " ", options: .regularExpression) }
        guard rest.lowercased().split(whereSeparator: { !$0.isLetter }).allSatisfy({ plainWords.contains(String($0)) }) else { return has(completeDate) ? found : nil }
        if has(dayWord) { return moved(days(from: now, to: sent)) }
        if has(weekday) {
            // The first such day after the message.
            let distance = (calendar.component(.weekday, from: found) - calendar.component(.weekday, from: sent) + 7) % 7
            return moved(days(from: found, to: sent) + (distance == 0 ? 7 : distance))
        }
        return has(timeOfDay) ? moved(days(from: found, to: sent)) : nil
    }
    static func render(_ value: AttributedString, enabled: Bool, sent: Date? = nil) -> AttributedString {
        guard enabled else { return value }
        let source = String(value.characters)
        guard source.utf16.count <= 16_384, let detector else { return value }
        var result = value
        for match in detector.matches(in: source, range: NSRange(source.startIndex..., in: source)).reversed() {
            guard let date = match.date, date.timeIntervalSince1970 >= 0, date.timeIntervalSince1970 <= 253_402_214_400,
                  let raw = Range(match.range, in: source), let start = AttributedString.Index(raw.lowerBound, within: result), let end = AttributedString.Index(raw.upperBound, within: result),
                  !result[start..<end].runs.contains(where: { $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true }) else { continue }
            let label = String(source[raw])
            guard label.range(of: brokenTime, options: .regularExpression) == nil else { continue }
            guard let date = Self.date(date, in: label, sent: sent), date.timeIntervalSince1970 >= 0 else { continue }
            let timed = label.range(of: timeOfDay, options: .regularExpression) != nil
            let selected = Selection(date: date, allDay: !timed, text: label)
            result[start..<end].link = selected.destination
            result[start..<end].foregroundColor = NativeChatColors.accent
        }
        return result
    }
}
