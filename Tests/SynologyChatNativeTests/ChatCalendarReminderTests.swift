import XCTest
@testable import SynologyChatNative

final class ChatCalendarReminderTests:XCTestCase {
    private func json(_ reminder:ChatCalendarReminder) throws -> ChatJSON {
        try JSONDecoder().decode(ChatJSON.self,from:JSONEncoder().encode(reminder.parameters()))
    }
    func testRelativeUnitsDirectionAndReferencePreserveSignedMinutes() throws {
        var r = ChatCalendarReminder()
        for unit in ChatCalendarReminder.Unit.allCases {
            r.unit = unit;r.amount = 2
            for reference in ChatCalendarReminder.Reference.allCases {
                r.reference = reference
                for direction in ChatCalendarReminder.Direction.allCases {
                    r.direction = direction
                    let value = try json(r)
                    XCTAssertEqual(value["duration"]?["minutes"],.integer(2 * unit.rawValue * (direction == .before ? -1 : 1)))
                    XCTAssertEqual(value["duration"]?["related"],.string(reference.rawValue))
                    XCTAssertEqual(value["action"],.string("DISPLAY"));XCTAssertNil(value["datetime"])
                }
            }
        }
        r.amount = 0;XCTAssertEqual(try json(r)["duration"]?["minutes"],.integer(0))
    }
    func testInvalidRawNumberAndOverflowCannotKeepAnOldValidAmount() throws {
        for raw in ["", "abc", "-1", "+2", "1.5", " 2", "2 ", "١", "9223372036854775808"] {
            XCTAssertNil(ChatCalendarReminder.nonnegativeInteger(raw),raw)
        }
        XCTAssertEqual(ChatCalendarReminder.nonnegativeInteger("0"),0)
        XCTAssertEqual(ChatCalendarReminder.nonnegativeInteger("15"),15)
        var r = ChatCalendarReminder();r.amount = -1;XCTAssertThrowsError(try r.parameters())
        r.amount = Int64.max;r.unit = .weeks;XCTAssertThrowsError(try r.parameters())
        r.unit = .minutes;XCTAssertNoThrow(try r.parameters())
    }
    func testAbsoluteReminderUsesUtcEpochAndIgnoresInactiveInvalidRelativeFields() throws {
        var r = ChatCalendarReminder();r.kind = .absolute;r.date = Date(timeIntervalSince1970:1894701600.9);r.amount = -1
        let value = try json(r)
        XCTAssertEqual(value["datetime"]?["utc_seconds"],.integer(1894701600));XCTAssertNil(value["duration"])
        for seconds in [-1,Double.infinity,Double.nan,253_402_214_401] {
            r.date = Date(timeIntervalSince1970:seconds);XCTAssertThrowsError(try r.parameters())
        }
    }
    func testCanonicalReadbackAllowsOrderingButRejectsChangesMissingAndExtraReminders() throws {
        let a = ChatCalendarReminder()
        var b = ChatCalendarReminder();b.reference = .end;b.direction = .after;b.amount = 5
        let aj = try json(a),bj = try json(b)
        XCTAssertTrue(try ChatCalendarReminder.matches([bj,aj],requested:[a,b]))
        XCTAssertFalse(try ChatCalendarReminder.matches([aj],requested:[a,b]))
        XCTAssertFalse(try ChatCalendarReminder.matches([aj,aj],requested:[a,b]))
        XCTAssertFalse(try ChatCalendarReminder.matches([aj,bj,bj],requested:[a,b]))
        for (key,value):(String,ChatJSON) in [("action",.string("EMAIL")),("type",.string("datetime")),("description",.string("Changed")),("duration",.object(["related":.string("end"),"minutes":.integer(-10)])),("ical_extra_info",.array([.object(["key":.string("REPEAT"),"value":.string("2")])]))] {
            guard case .object(var changed) = aj else { return XCTFail() }
            changed[key] = value
            XCTAssertFalse(try a.matches(.object(changed)),key)
        }
        guard case .object(var missing) = aj else { return XCTFail() }
        missing["duration"] = nil;XCTAssertFalse(try a.matches(.object(missing)))
        XCTAssertTrue(try ChatCalendarReminder.matches([],requested:[]))
        XCTAssertFalse(try ChatCalendarReminder.matches([aj],requested:[]))
    }
}
