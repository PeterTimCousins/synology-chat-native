import Foundation

/// Calendar v5 and Sharing v1, recovered from Synology Calendar's external popup.
struct ChatCalendar: Decodable, Equatable, Identifiable {
    enum Kind: String { case event, todo }
    let cal_id: String
    let original_cal_id: String
    let cal_displayname: String
    let original_ug_name: String
    let cal_privilege: String
    let cal_type: String
    let cal_public_sharing_id: String?
    let is_hidden_in_list: Bool?
    var id: String { cal_id }
    var writable: Bool { isWritable(kind: .event) }
    func isWritable(kind: Kind) -> Bool {
        !cal_id.isEmpty && !original_cal_id.isEmpty && !original_ug_name.isEmpty && cal_privilege == "RW" && cal_type == kind.rawValue && is_hidden_in_list != true
    }
    func eligible(owner: String, kind: Kind = .event) -> Bool {
        isWritable(kind: kind) && original_ug_name == owner && cal_public_sharing_id == ""
    }
}

extension ChatAPIError {
    /// No answer about a calendar. Leaving it out of the list would look as if it did not exist.
    var leavesCalendarUnknown: Bool {
        switch self {
        case .connection, .http(408), .http(500...599): return true
        default: return isExpiredSession
        }
    }
}
struct ChatCalendarSettings: Decodable { let time_zone: String }
struct ChatCalendarFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
struct ChatCalendarDraft: Equatable {
    var calendarID: String
    var title: String
    var start: Date
    /// Inclusive civil end date for all-day events, exclusive instant otherwise.
    var end: Date
    var allDay: Bool
    var timeZoneID: String
    var notes = ""
    var location = ""
    var recurrence = ChatCalendarRecurrence()
    var reminders: [ChatCalendarReminder] = []
    var attendees:[ChatCalendarAttendee] = []

    func parameters(calendar: ChatCalendar) throws -> [String: ChatParameter] {
        guard calendarID == calendar.id, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.utf16.count <= 1000, start.timeIntervalSince1970.isFinite, end.timeIntervalSince1970.isFinite,
              let zone = TimeZone(identifier: timeZoneID) else { throw ChatAPIError.invalidResponse }
        let first: Double, last: Double
        if allDay {
            var local = Calendar(identifier: .gregorian); local.timeZone = zone
            var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let startParts = local.dateComponents([.year, .month, .day], from: start)
            let endParts = local.dateComponents([.year, .month, .day], from: end)
            guard let a = utc.date(from: startParts), let b = utc.date(from: endParts), b >= a,
                  let exclusive = utc.date(byAdding: .day, value: 1, to: b) else { throw ChatAPIError.invalidResponse }
            first = a.timeIntervalSince1970; last = exclusive.timeIntervalSince1970
        } else {
            first = floor(start.timeIntervalSince1970); last = floor(end.timeIntervalSince1970)
            guard last > first else { throw ChatAPIError.invalidResponse }
        }
        guard first >= 0, last <= 253_402_214_400 else { throw ChatAPIError.invalidResponse }
        try ChatCalendarAttendee.validate(attendees)
        let repeating = try recurrence.parameters(start:Date(timeIntervalSince1970:first))
        var result: [String: ChatParameter] = ["cal_id": .string(calendar.id), "original_cal_id": .string(calendar.original_cal_id),
                "summary": .string(title), "is_all_day": .bool(allDay), "tz_id": .string(allDay ? "" : zone.identifier),
                "dtstart": .integer(Int64(first)), "dtend": .integer(Int64(last)), "is_repeat_evt": .bool(repeating != nil),
                "color": .string(""), "description": .string(notes), "participant": .array(try attendees.map { .object(try $0.parameters()) }), "notify_setting": .array(try reminders.map { .object(try $0.parameters()) }),
                "from_syno_app_url": .object(["app": .string("SYNO.SDS.Chat.Application")])]
        if let repeating { result["repeat_setting"] = .object(repeating) }
        if !location.isEmpty {
            result["location_info"] = .object(["map_type":.string(""),"name":.string(location),"address":.string(""),"place_id":.string(""),"gps":.object(["lat":.integer(-1),"lng":.integer(-1)])])
        }
        return result
    }
}

struct ChatCalendarEvent: Decodable {
    let evt_id: ChatJSON
    let original_cal_id: String
    let summary: String
    let dtstart: Int64
    let dtend: Int64
    let is_all_day: Bool
    let participant: [ChatJSON]
    let notify_setting: [ChatJSON]
    let is_repeat_evt: Bool
    let tz_id: String
    let description: String?
    let location_info: ChatJSON?
    let repeat_setting: ChatJSON?
    var id: ChatParameter? {
        switch evt_id {
        case .string(let id) where !id.isEmpty: return .string(id)
        case .integer(let id) where id > 0: return .integer(id)
        default: return nil
        }
    }
    func matches(_ draft: ChatCalendarDraft, calendar: ChatCalendar,organizer:String? = nil) throws -> Bool {
        let p = try draft.parameters(calendar: calendar)
        guard case .integer(let first) = p["dtstart"], case .integer(let last) = p["dtend"] else { return false }
        let recurrenceMatches: Bool
        if is_repeat_evt { recurrenceMatches = try draft.recurrence.matches(repeat_setting,start:Date(timeIntervalSince1970:Double(first))) }
        else { recurrenceMatches = true }
        let remindersMatch = try ChatCalendarReminder.matches(notify_setting,requested:draft.reminders)
        let attendeesMatch = try ChatCalendarAttendee.matches(participant,requested:draft.attendees,organizer:organizer)
        return id != nil && original_cal_id == calendar.original_cal_id && summary == draft.title && dtstart == first && dtend == last && is_all_day == draft.allDay && attendeesMatch && remindersMatch && is_repeat_evt == (draft.recurrence.frequency != .none) && tz_id == (draft.allDay ? "" : draft.timeZoneID)
            && (description ?? "") == draft.notes && locationMatches(draft.location)
            && recurrenceMatches
    }
    private func locationMatches(_ name: String) -> Bool {
        guard let location_info else { return name.isEmpty }
        if location_info == .null { return name.isEmpty }
        guard case .object = location_info else { return false }
        if let gps = location_info["gps"] {
            guard case .object = gps else { return false }
            for key in ["lat","lng"] {
                switch gps[key] { case .integer(-1),.number(-1):break;default:return false }
            }
        }
        for key in ["map_type","address","place_id"] {
            if let value = location_info[key],value != .string("") { return false }
        }
        return (location_info["name"] ?? .string("")) == .string(name)
    }
}

extension ChatAPIClient {
    func calendarDetectionEnabled() async throws -> Bool {
        let value: ChatJSON = try await perform(requestForCall(api: "SYNO.Chat.User.Preference", method: "get", version: 4))
        guard case .bool(let enabled) = value["preferences"]?["calendar_enable"] else { throw ChatAPIError.invalidResponse }
        return enabled
    }
    func setCalendarDetectionEnabled(_ enabled:Bool) async throws {
        try await callVoid(api:"SYNO.Chat.User.Preference",method:"set",version:4,parameters:["calendar_enable":.bool(enabled)])
    }
    func calendars(kind: ChatCalendar.Kind = .event) async throws -> [ChatCalendar] {
        struct Response: Decodable { let list: [ChatCalendar] }
        let response: Response = try await perform(requestForCall(api: "SYNO.Cal.Cal", method: "list", version: 5, parameters: ["cal_type": .string(kind.rawValue)]))
        return response.list
    }
    func calendarSettings() async throws -> ChatCalendarSettings {
        try await perform(requestForCall(api: "SYNO.Cal.Setting", method: "get", version: 5))
    }
    /// Shared aliases and original IDs are distinct in Calendar v5. Revalidate
    /// the exact destination reviewed by the user before creating an event.
    func writableCalendar(_ calendar:ChatCalendar, kind:ChatCalendar.Kind = .event) async throws -> ChatCalendar {
        let fresh:ChatCalendar = try await perform(requestForCall(api:"SYNO.Cal.Cal",method:"get",version:5,parameters:["cal_id":.string(calendar.id)]))
        guard fresh.isWritable(kind:kind),fresh.id == calendar.id,fresh.original_cal_id == calendar.original_cal_id,
              fresh.original_ug_name == calendar.original_ug_name,fresh.cal_displayname == calendar.cal_displayname,
              fresh.cal_public_sharing_id == calendar.cal_public_sharing_id else {
            throw ChatCalendarFailure(message:kind == .event
                ? "This calendar's destination or permissions changed. Reload calendars and review your choice before creating the event."
                : "This task list's destination or permissions changed. Refresh your task lists and review your choice.")
        }
        return fresh
    }
    func privateCalendar(_ calendar: ChatCalendar, owner: String, kind:ChatCalendar.Kind = .event) async throws -> ChatCalendar {
        let fresh = try await writableCalendar(calendar, kind:kind)
        guard fresh.eligible(owner:owner, kind:kind) else {
            throw ChatCalendarFailure(message: kind == .event
                ? NativeLocalizedStrings.text("This calendar is no longer writable and private to your account. Choose another calendar.")
                : NativeLocalizedStrings.text("This task list is no longer writable and private to your account. Choose another task list."))
        }
        let sharing: ChatJSON = try await perform(requestForCall(api: "SYNO.Cal.Sharing", method: "get", version: 1, parameters: ["cal_id": .string(calendar.id)]))
        guard case .object(let acl) = sharing[calendar.id], Set(acl.keys) == ["DSM_USER", "DSM_GROUP"],
              acl.values.allSatisfy({ if case .array(let entries) = $0 { return entries.isEmpty }; return false }) else {
            throw ChatCalendarFailure(message: kind == .event
                ? NativeLocalizedStrings.text("This calendar has sharing permissions, or its privacy could not be verified. Use an unshared calendar owned by your account.")
                : NativeLocalizedStrings.text("This task list has sharing permissions, or its privacy could not be verified. Choose an unshared task list."))
        }
        return fresh
    }
    func createCalendarEvent(_ draft: ChatCalendarDraft, calendar: ChatCalendar) async throws -> ChatCalendarEvent {
        try await perform(requestForCall(api: "SYNO.Cal.Event", method: "create", version: 5, parameters: draft.parameters(calendar: calendar)))
    }
    func calendarEvent(_ event: ChatCalendarEvent) async throws -> ChatCalendarEvent {
        guard let id = event.id else { throw ChatAPIError.invalidResponse }
        return try await perform(requestForCall(api: "SYNO.Cal.Event", method: "get", version: 5, parameters: ["evt_id": id]))
    }
}
