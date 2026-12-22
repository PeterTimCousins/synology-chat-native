import XCTest
@testable import SynologyChatNative

final class ChatCalendarRecurrenceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970:1686009600)
    private func json(_ value:ChatCalendarRecurrence) throws -> ChatJSON {
        try JSONDecoder().decode(ChatJSON.self,from:JSONEncoder().encode(ChatParameter.object(try XCTUnwrap(value.parameters(start:start)))))
    }
    func testMalformedNumericEditingCannotRetainAValidRuleValue() throws {
        for text in ["", " ", "abc", "0", "-1", "1.5", "9223372036854775808"] {
            XCTAssertNil(ChatCalendarRecurrence.positiveInteger(text))
            var rule = ChatCalendarRecurrence();rule.frequency = .day
            rule.interval = ChatCalendarRecurrence.positiveInteger(text) ?? 0
            XCTAssertThrowsError(try rule.parameters(start:start))
            rule.interval = 1;rule.ending = .count;rule.count = ChatCalendarRecurrence.positiveInteger(text) ?? 0
            XCTAssertThrowsError(try rule.parameters(start:start))
        }
        XCTAssertEqual(ChatCalendarRecurrence.positiveInteger(" 42 "),42)
        XCTAssertEqual(ChatCalendarRecurrence.positiveInteger("9223372036854775807"),Int64.max)
    }
    func testDefaultNonRecurringIgnoresDormantControlsAndDoesNotEmitRule() throws {
        var rule = ChatCalendarRecurrence();rule.interval = -1;rule.count = -1;rule.ending = .count
        XCTAssertNil(try rule.parameters(start:start))
    }
    func testDocumentedDailyDateRuleAndAllFourCadencesEncodeWithoutConvertingToRRULE() throws {
        var rule = ChatCalendarRecurrence();rule.frequency = .day;rule.ending = .date;rule.until = Date(timeIntervalSince1970:1686189600)
        let encoded = try json(rule)
        XCTAssertEqual(encoded["type"],.string("day"));XCTAssertEqual(encoded["interval"],.integer(1))
        XCTAssertEqual(encoded["end"]?["type"],.string("date"));XCTAssertEqual(encoded["end"]?["date"],.integer(1686189600))
        XCTAssertTrue(try rule.matches(encoded,start:start))
        for frequency in [ChatCalendarRecurrence.Frequency.day,.week,.month,.year] {
            rule.frequency = frequency;rule.weekdays = [.tuesday];rule.interval = 3
            XCTAssertEqual(try json(rule)["type"],.string(frequency.rawValue));XCTAssertTrue(try rule.matches(json(rule),start:start))
        }
    }
    func testRecurrenceCutoffPreservesExplicitInstantAcrossDaylightSaving() throws {
        let iso = ISO8601DateFormatter()
        let first = try XCTUnwrap(iso.date(from:"2026-03-22T10:00:00Z")),cutoff = try XCTUnwrap(iso.date(from:"2026-03-29T09:00:00Z"))
        var rule = ChatCalendarRecurrence();rule.frequency = .week;rule.weekdays = [.sunday];rule.ending = .date;rule.until = cutoff
        let parameters = try XCTUnwrap(rule.parameters(start:first))
        let data = try JSONEncoder().encode(ChatParameter.object(parameters))
        let json = try JSONDecoder().decode(ChatJSON.self,from:data)
        XCTAssertEqual(json["end"]?["date"],.integer(Int64(cutoff.timeIntervalSince1970)))
        XCTAssertTrue(try rule.matches(json,start:first))
    }
    func testWeeklyCanonicalCaseAndOrderNormalizeButChangedDuplicateOrUnknownDaysFail() throws {
        var rule = ChatCalendarRecurrence();rule.frequency = .week;rule.weekdays = [.monday,.friday];rule.interval = 2
        let base: [String:ChatJSON] = ["type":.string("week"),"interval":.integer(2),"weekday":.array([.string("friday"),.string("MONDAY")]),"week_start_day":.string("monday"),"end":.object(["type":.string("never")])]
        XCTAssertTrue(try rule.matches(.object(base),start:start))
        for days:[ChatJSON] in [[.string("monday")],[.string("monday"),.string("monday")],[.string("monday"),.string("holiday")]] {
            var changed = base;changed["weekday"] = .array(days);XCTAssertFalse(try rule.matches(.object(changed),start:start))
        }
        for first in ["Sunday","unknown"] { var changed = base;changed["week_start_day"] = .string(first);XCTAssertFalse(try rule.matches(.object(changed),start:start)) }
    }
    func testPositiveIntervalCountAndCutoffValidationAndMonthlyPatternReadback() throws {
        var rule = ChatCalendarRecurrence();rule.frequency = .day;rule.interval = 0
        XCTAssertThrowsError(try rule.parameters(start:start));rule.interval = 1;rule.ending = .count;rule.count = 0
        XCTAssertThrowsError(try rule.parameters(start:start));rule.count = 5;XCTAssertEqual(try json(rule)["end"]?["count"],.integer(5))
        rule.ending = .date
        for time in [start.timeIntervalSince1970-1,Double.infinity,Double.nan,253_402_214_401] {
            rule.until = Date(timeIntervalSince1970:time);XCTAssertThrowsError(try rule.parameters(start:start))
        }
        rule.until = start;XCTAssertNoThrow(try rule.parameters(start:start))
        rule.frequency = .week;rule.weekdays = [];XCTAssertThrowsError(try rule.parameters(start:start))
        rule.weekdays = [.tuesday];rule.weekStart = .tuesday;XCTAssertThrowsError(try rule.parameters(start:start))
        rule.frequency = .month;rule.monthOption = .dayOfWeek
        var returned = try json(rule)
        XCTAssertTrue(try rule.matches(returned,start:start))
        if case .object(var fields) = returned { fields["month_option"] = .string("day_of_month");returned = .object(fields) }
        XCTAssertFalse(try rule.matches(returned,start:start))
    }
}
