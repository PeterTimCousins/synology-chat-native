import Foundation

/// A Calendar v5 task may omit either date. An all-day due date is inclusive.
struct ChatCalendarTaskDraft: Equatable {
    var listID: String
    var title: String
    var timeZoneID: String
    var start: Date?
    var due: Date?
    var allDay = false
    var notes = ""
    var reminders: [ChatCalendarReminder] = []

    func parameters(list: ChatCalendar) throws -> [String: ChatParameter] {
        guard list.id == listID, list.isWritable(kind: .todo),
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.utf16.count <= 1000, let zone = TimeZone(identifier: timeZoneID) else {
            throw ChatAPIError.invalidResponse
        }
        let first = try start.map { try seconds($0, zone: zone) }
        let last = try due.map { try seconds($0, zone: zone) }
        if let first, let last, first > last { throw ChatAPIError.invalidResponse }
        for reminder in reminders {
            if reminder.kind == .relative {
                guard (reminder.reference == .start ? first : last) != nil else { throw ChatAPIError.invalidResponse }
            } else if first == nil && last == nil { throw ChatAPIError.invalidResponse }
        }
        var fields: [String: ChatParameter] = [
            "original_cal_id": .string(list.original_cal_id), "summary": .string(title),
            "tz_id": .string(allDay && (first != nil || last != nil) ? "" : zone.identifier),
            "has_start_time": .bool(first != nil), "has_end_time": .bool(last != nil),
            "description": .string(notes), "percent_complete": .integer(0)
        ]
        if first != nil || last != nil { fields["is_all_day"] = .bool(allDay) }
        if let first { fields["dtstart"] = .integer(first) }
        if let last { fields["due"] = .integer(last) }
        if !reminders.isEmpty { fields["notify_setting"] = .array(try reminders.map { .object(try $0.parameters(for: .todo)) }) }
        return fields
    }

    private func seconds(_ date: Date, zone: TimeZone) throws -> Int64 {
        let raw = date.timeIntervalSince1970
        guard raw.isFinite, raw >= 0, raw <= 253_402_214_400 else { throw ChatAPIError.invalidResponse }
        guard allDay else { return Int64(floor(raw)) }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = local.dateComponents([.year, .month, .day], from: date)
        guard let midnight = utc.date(from: day), midnight.timeIntervalSince1970 >= 0 else { throw ChatAPIError.invalidResponse }
        return Int64(midnight.timeIntervalSince1970)
    }
}

struct ChatCalendarTask: Decodable {
    let evt_id: Int64
    let original_cal_id: String
    let owner_name: String
    let summary: String
    let description: String
    let has_start_time: Bool
    let has_end_time: Bool
    let dtstart: Int64?
    let due: Int64?
    let is_all_day: Bool?
    let tz_id: String?
    let percent_complete: Int
    let notify_setting: [ChatJSON]?

    func matches(_ draft: ChatCalendarTaskDraft, list: ChatCalendar, owner: String) throws -> Bool {
        let fields = try draft.parameters(list: list)
        func matchesDate(_ key: String, present: Bool, value: Int64?) -> Bool {
            if case let .integer(expected) = fields[key] { return present && value == expected }
            return !present && (value == nil || value == 0)
        }
        guard evt_id > 0, original_cal_id == list.original_cal_id, owner_name == owner,
              summary == draft.title, description == draft.notes, percent_complete == 0,
              matchesDate("dtstart", present: has_start_time, value: dtstart),
              matchesDate("due", present: has_end_time, value: due) else { return false }
        if has_start_time || has_end_time {
            guard is_all_day == draft.allDay, draft.allDay || tz_id == draft.timeZoneID else { return false }
        }
        return try ChatCalendarReminder.matches(notify_setting ?? [], requested: draft.reminders, for: .todo)
    }
}

extension ChatAPIClient {
    /// Perform one create and verify its canonical result by ID. Callers own
    /// the recovery record before dispatch, including any failed readback.
    func createCalendarTask(_ draft: ChatCalendarTaskDraft, list: ChatCalendar, owner: String,
                            checkSession: () throws -> Void = {}) async throws -> ChatCalendarTask {
        try await confirmCalendarTask(sendCalendarTask(draft, list: list), draft, list: list, owner: owner, checkSession: checkSession)
    }
    /// Only this request creates something. A refused check afterwards does not mean that nothing was created.
    func sendCalendarTask(_ draft: ChatCalendarTaskDraft, list: ChatCalendar) async throws -> Int64 {
        struct Receipt: Decodable { let evt_id: Int64 }
        let receipt: Receipt = try await perform(requestForCall(api: "SYNO.Cal.Todo", method: "create", version: 5, parameters: draft.parameters(list: list)))
        return receipt.evt_id
    }
    func confirmCalendarTask(_ id: Int64, _ draft: ChatCalendarTaskDraft, list: ChatCalendar, owner: String,
                             checkSession: () throws -> Void = {}) async throws -> ChatCalendarTask {
        try checkSession()
        guard id > 0 else { throw ChatAPIError.invalidResponse }
        let task: ChatCalendarTask = try await perform(requestForCall(api: "SYNO.Cal.Todo", method: "get", version: 5, parameters: ["evt_id": .integer(id)]))
        try checkSession()
        guard task.evt_id == id, try task.matches(draft, list: list, owner: owner) else { throw ChatAPIError.invalidResponse }
        return task
    }
}
