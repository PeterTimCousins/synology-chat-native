import Foundation

/// A receipt prevents replay after process exit. It stores no event title,
/// dates, calendar name, message text, credentials, or participant information.
struct ChatCalendarCreationIntent: ChatAccountActionRecord {
    static let journalFolder = "CalendarCreations"
    let id: Int64
    let channelID: Int64
    let operationID: UUID
    let createdAt: Double
    init(post: ChatPost) {
        id = post.id; channelID = post.channel_id
        operationID = UUID(); createdAt = Date().timeIntervalSince1970
    }
    func validate() throws {
        guard id > 0, channelID > 0, createdAt.isFinite, createdAt > 0,
              createdAt < Date.distantFuture.timeIntervalSince1970 else { throw ChatAPIError.invalidResponse }
    }
}
typealias ChatCalendarCreationJournal = ChatAccountActionJournal<ChatCalendarCreationIntent>
