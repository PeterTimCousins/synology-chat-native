import Foundation

struct ChatScheduledMessage:Decodable,Identifiable,Equatable {
    let cronjob_id:Int64
    let message:String
    let send_at:Double
    var id:Int64 { cronjob_id }
    var date:Date { Date(timeIntervalSince1970:send_at/1000) }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.send_at == rhs.send_at && lhs.message.utf8.elementsEqual(rhs.message.utf8)
    }
    func validate() throws {
        guard id > 0,send_at.isFinite,send_at > 0,send_at < 253402300800000,ChatMessageText.isAllowed(message),!message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw ChatAPIError.invalidResponse }
    }
}

struct ChatScheduledEditAttempt: Identifiable {
    let id = UUID()
    let original: ChatScheduledMessage
    let draft: ChatScheduleDraft
    let requested: ChatScheduledMessage
}

enum ChatScheduleEntry: String, Identifiable {
    case independent, messageDraft
    var id: Self { self }
}

enum ChatScheduleDelay: Int, CaseIterable {
    case tenMinutes = 10, twentyMinutes = 20, oneHour = 60, twoHours = 120
    case fourHours = 240, eightHours = 480, oneDay = 1440

    func date(from submission: Date) -> Date { submission.addingTimeInterval(TimeInterval(rawValue * 60)) }

    var title: String {
        switch self {
        case .tenMinutes, .twentyMinutes: return NativeLocalizedStrings.integer("In %lld minutes", Int64(rawValue))
        case .oneHour: return NativeLocalizedStrings.text("In 1 hour")
        case .oneDay: return NativeLocalizedStrings.text("In 1 day")
        case .twoHours, .fourHours, .eightHours: return NativeLocalizedStrings.integer("In %lld hours", Int64(rawValue / 60))
        }
    }
}

struct ChatScheduleDraft:Equatable {
    var message = ""
    var date = defaultDate()
    var delay: ChatScheduleDelay?
    static func defaultDate(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
              let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: tomorrow) else {
            return now.addingTimeInterval(24 * 60 * 60)
        }
        return noon
    }
    // Only clear the ordinary composer if it still contains the draft that opened scheduling.
    var sourceComposerText:String? = nil
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.date == rhs.date && lhs.delay == rhs.delay && lhs.message.utf8.elementsEqual(rhs.message.utf8)
            && lhs.sourceComposerText.map { Data($0.utf8) } == rhs.sourceComposerText.map { Data($0.utf8) }
    }
    var milliseconds:Double { (date.timeIntervalSince1970*1000).rounded(.down) }
    static func minutePrecision(_ date:Date) -> Date { Date(timeIntervalSince1970:floor(date.timeIntervalSince1970/60)*60) }
    func validated(now:Date = Date()) throws -> ChatScheduleDraft {
        guard ChatMessageText.isAllowed(message) else { throw ChatScheduleFailure(uncertain:false,message:NativeLocalizedStrings.text("Scheduled messages have a 2,000-character limit.")) }
        var value = self;value.message = message.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.message.isEmpty else { throw ChatScheduleFailure(uncertain:false,message:NativeLocalizedStrings.text("Write a message before scheduling it.")) }
        if let delay {
            value.date = delay.date(from: now)
            value.delay = nil
        }
        let milliseconds = value.milliseconds
        guard milliseconds.isFinite,milliseconds > now.timeIntervalSince1970*1000,milliseconds < 253402300800000 else { throw ChatScheduleFailure(uncertain:false,message:NativeLocalizedStrings.text("Choose a time in the future.")) }
        value.date = Date(timeIntervalSince1970:milliseconds/1000)
        return value
    }
}

enum ChatScheduleCancellationOutcome {
    case cancelled, absentAfterDeadline, absentWithoutServerTime

    var notice: String? {
        switch self {
        case .cancelled: return nil
        case .absentAfterDeadline:
            return NativeLocalizedStrings.text("The scheduled message is no longer pending and its delivery time has passed. Check the conversation to see whether it was sent.")
        case .absentWithoutServerTime:
            return NativeLocalizedStrings.text("The scheduled message is no longer pending. The server time could not be checked. Check the conversation to see whether it was sent.")
        }
    }
}

struct ChatScheduleFailure:LocalizedError {
    let uncertain:Bool
    let message:String
    var errorDescription:String? { message }
}
