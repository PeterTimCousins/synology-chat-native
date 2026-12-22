import Foundation

/// Calendar API v5 repeat_obj (official API Guide, June 2024, pp.68–69).
struct ChatCalendarRecurrence: Equatable {
    enum Frequency: String, CaseIterable, Identifiable {
        case none = "", day, week, month, year
        var id: String { rawValue }
        var title: String { switch self { case .none:return "Never";case .day:return "Daily";case .week:return "Weekly";case .month:return "Monthly";case .year:return "Yearly" } }
    }
    enum Weekday: String, CaseIterable, Identifiable {
        case sunday = "Sunday", monday = "Monday", tuesday = "Tuesday", wednesday = "Wednesday", thursday = "Thursday", friday = "Friday", saturday = "Saturday"
        var id: String { rawValue }
    }
    enum MonthOption: String, CaseIterable, Identifiable {
        case dayOfMonth = "day_of_month", dayOfWeek = "day_of_week"
        var id: String { rawValue }
        var title: String { self == .dayOfMonth ? "Same day of the month" : "Same weekday of the month" }
    }
    enum Ending: String, CaseIterable, Identifiable {
        case never, count, date
        var id: String { rawValue }
        var title: String { switch self { case .never:return "Never";case .count:return "After occurrences";case .date:return "On date and time" } }
    }
    var frequency = Frequency.none
    var interval: Int64 = 1
    var weekdays: Set<Weekday> = []
    var weekStart = Weekday.monday
    var monthOption = MonthOption.dayOfMonth
    var ending = Ending.never
    var count: Int64 = 1
    var until = Date()

    static func positiveInteger(_ text: String) -> Int64? {
        guard let value = Int64(text.trimmingCharacters(in:.whitespacesAndNewlines)),value > 0 else { return nil }
        return value
    }
    func parameters(start: Date) throws -> [String: ChatParameter]? {
        guard frequency != .none else { return nil }
        guard interval > 0, frequency != .week || (!weekdays.isEmpty && [.sunday,.monday,.saturday].contains(weekStart)) else { throw ChatAPIError.invalidResponse }
        let end: [String: ChatParameter]
        switch ending {
        case .never: end = ["type":.string("never"),"count":.integer(0),"date":.integer(0)]
        case .count:
            guard count > 0 else { throw ChatAPIError.invalidResponse }
            end = ["type":.string("count"),"count":.integer(count),"date":.integer(0)]
        case .date:
            let time = floor(until.timeIntervalSince1970)
            guard time.isFinite, time >= floor(start.timeIntervalSince1970), time >= 0, time <= 253_402_214_400 else { throw ChatAPIError.invalidResponse }
            end = ["type":.string("date"),"count":.integer(0),"date":.integer(Int64(time))]
        }
        return ["type":.string(frequency.rawValue),"interval":.integer(interval),
                "weekday":.array(frequency == .week ? Weekday.allCases.filter(weekdays.contains).map { .string($0.rawValue) } : []),
                "week_start_day":.string(frequency == .week ? weekStart.rawValue : ""),
                "month_option":.string(frequency == .month ? monthOption.rawValue : ""),"end":.object(end)]
    }
    /// The guide's examples use lowercase weekdays; the table capitalizes them.
    /// Accept either case and ordering, while rejecting duplicates/unknown days.
    func matches(_ json: ChatJSON?, start: Date) throws -> Bool {
        guard let expected = try parameters(start:start), let json, case .object = json,
              json["type"] == .string(frequency.rawValue), json["interval"] == .integer(interval),
              case .object(let end) = json["end"],end["type"] == .string(ending.rawValue) else { return false }
        if frequency == .week {
            guard case .array(let days) = json["weekday"],case .string(let first) = json["week_start_day"] else { return false }
            let names = days.compactMap { value -> String? in if case .string(let name) = value { return name.lowercased() };return nil }
            guard names.count == days.count,Set(names).count == names.count,Set(names) == Set(weekdays.map { $0.rawValue.lowercased() }),first.lowercased() == weekStart.rawValue.lowercased() else { return false }
        }
        if frequency == .month, json["month_option"] != .string(monthOption.rawValue) { return false }
        guard case .object(let expectedEnd) = expected["end"] else { return false }
        if ending == .count, case .integer(let n) = expectedEnd["count"],end["count"] != .integer(n) { return false }
        if ending == .date, case .integer(let t) = expectedEnd["date"],end["date"] != .integer(t) { return false }
        return true
    }
}
