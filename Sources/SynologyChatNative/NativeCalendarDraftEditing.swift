import Foundation
import SwiftUI

/// How the event form behaves while someone changes it, and why it cannot be saved yet.
extension ChatCalendarDraft {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID) ?? .current
        return calendar
    }
    /// A new start moves the end along, so the event stays as long as it was.
    mutating func moveStart(to new: Date) {
        if allDay {
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: end)).day ?? 0
            end = calendar.date(byAdding: .day, value: max(days, 0), to: new) ?? new
        } else {
            let length = end.timeIntervalSince(start)
            end = new.addingTimeInterval(length > 0 ? length : 3600)
        }
        start = new
    }
    /// The last day of an all-day event can be its first day. An event with times needs a later end.
    mutating func setAllDay(_ on: Bool) {
        allDay = on
        if !on, end <= start { end = start.addingTimeInterval(3600) }
    }
    /// What has to change before the event can be saved.
    func problem(in calendar: ChatCalendar) -> String? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return NativeLocalizedStrings.text("Give the event a title.") }
        if title.utf16.count > Self.maximumTitle { return NativeLocalizedStrings.text("The title is too long. Use up to 1,000 characters.") }
        if allDay {
            if self.calendar.startOfDay(for: end) < self.calendar.startOfDay(for: start) { return NativeLocalizedStrings.text("The last day cannot be before the first day.") }
        } else if floor(end.timeIntervalSince1970) <= floor(start.timeIntervalSince1970) { return NativeLocalizedStrings.text("The end must be after the start.") }
        do { _ = try parameters(calendar: calendar); return nil }
        catch let failure as ChatCalendarFailure { return failure.message }
        catch { return NativeLocalizedStrings.text("Check the dates, repeat options and reminders.") }
    }
    static let maximumTitle = 1000
    /// A long message does not fit in a title. Its beginning becomes the title, and the notes keep all of it.
    static func titleAndNotes(from message: String) -> (title: String, notes: String) {
        guard message.utf16.count > maximumTitle else { return (message, "") }
        var title = "", length = 0
        for character in message {
            length += character.utf16.count
            guard length <= maximumTitle else { break }
            title.append(character)
        }
        return (title, message)
    }
}

extension ChatDateLinks.Selection {
    /// A date without a time was found in the time zone of this Mac. It is the same day in the time zone of the calendar.
    func date(in timeZoneID: String) -> Date {
        guard allDay, let zone = TimeZone(identifier: timeZoneID) else { return date }
        var here = Calendar(identifier: .gregorian); here.timeZone = .current
        var there = here; there.timeZone = zone
        var day = here.dateComponents([.year, .month, .day], from: date); day.hour = 12
        return there.date(from: day) ?? date
    }
}
