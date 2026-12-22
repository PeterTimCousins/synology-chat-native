import Foundation

/// Calendar API v5 notify_obj and alarm_*_obj, API Guide pp.69–70.
/// Signed relative offsets follow VALARM/TRIGGER (RFC5545 §3.8.6.3).
struct ChatCalendarReminder: Equatable, Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case relative, absolute
        var id: String { rawValue }
        var title: String { self == .relative ? "Relative to event" : "On date and time" }
    }
    enum Reference: String, CaseIterable, Identifiable {
        case start, end
        var id: String { rawValue }
        var title: String { self == .start ? "Event start" : "Event end" }
    }
    enum Direction: String, CaseIterable, Identifiable {
        case before, after
        var id: String { rawValue }
        var title: String { self == .before ? "Before" : "After" }
    }
    enum Unit: Int64, CaseIterable, Identifiable {
        case minutes = 1, hours = 60, days = 1440, weeks = 10080
        var id: Int64 { rawValue }
        var title: String { switch self { case .minutes:return "Minutes";case .hours:return "Hours";case .days:return "Days";case .weeks:return "Weeks" } }
    }
    let id = UUID()
    var kind: Kind = .relative
    var reference: Reference = .start
    var direction: Direction = .before
    var amount: Int64 = 10
    var unit: Unit = .minutes
    var date = Date()
    static let description = "This is an event reminder"

    static func nonnegativeInteger(_ text: String) -> Int64? {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(text)
    }
    func parameters(for item: ChatCalendar.Kind = .event) throws -> [String:ChatParameter] {
        let description = item == .todo ? "This is a task reminder" : Self.description
        var result:[String:ChatParameter] = ["action":.string("DISPLAY"),"description":.string(description),"type":.string(kind == .relative ? "duration" : "datetime"),"ical_extra_info":.array([])]
        switch kind {
        case .relative:
            let (minutes,overflow) = amount.multipliedReportingOverflow(by:unit.rawValue)
            guard amount >= 0,!overflow else { throw ChatAPIError.invalidResponse }
            result["duration"] = .object(["related":.string(reference.rawValue),"minutes":.integer(direction == .before ? -minutes : minutes)])
        case .absolute:
            let seconds = floor(date.timeIntervalSince1970)
            guard seconds.isFinite,seconds >= 0,seconds <= 253_402_214_400 else { throw ChatAPIError.invalidResponse }
            result["datetime"] = .object(["utc_seconds":.integer(Int64(seconds))])
        }
        return result
    }
    func matches(_ json: ChatJSON, for item: ChatCalendar.Kind = .event) throws -> Bool {
        let expected = try JSONDecoder().decode(ChatJSON.self,from:JSONEncoder().encode(parameters(for: item)))
        guard case .object = json,
              json["action"] == expected["action"],json["type"] == expected["type"],json["description"] == expected["description"],
              json["ical_extra_info"] == nil || json["ical_extra_info"] == .array([]) else { return false }
        let key = kind == .relative ? "duration" : "datetime"
        guard case .object(let wanted) = expected[key],case .object(let actual) = json[key] else { return false }
        return wanted.allSatisfy { actual[$0.key] == $0.value }
    }
    /// Canonical APIs may reorder reminders. Match one-to-one so omissions,
    /// duplicates and changed triggers cannot falsely confirm the create.
    static func matches(_ actual: [ChatJSON], requested: [Self], for item: ChatCalendar.Kind = .event) throws -> Bool {
        guard actual.count == requested.count else { return false }
        var remaining = actual
        for reminder in requested {
            guard let index = try remaining.firstIndex(where:{ try reminder.matches($0, for: item) }) else { return false }
            remaining.remove(at:index)
        }
        return remaining.isEmpty
    }
}
