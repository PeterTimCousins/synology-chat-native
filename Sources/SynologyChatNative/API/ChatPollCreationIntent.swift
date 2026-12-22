import Foundation

/// Only operation metadata is persisted. Poll text, options and file paths stay in memory.
struct ChatPollCreationIntent:ChatAccountActionRecord {
    static let journalFolder = "PollCreations"
    let operationID:UUID
    let channelID:Int64
    let createdAt:Double
    var id:String { "create:\(channelID)" }
    init(channelID:Int64,now:Date = Date()) throws {
        operationID = UUID();self.channelID = channelID;createdAt = now.timeIntervalSince1970;try validate()
    }
    func validate() throws {
        guard channelID > 0,createdAt.isFinite,createdAt > 0,createdAt < Date.distantFuture.timeIntervalSince1970 else { throw ChatAPIError.invalidResponse }
    }
}
typealias ChatPollCreationJournal = ChatAccountActionJournal<ChatPollCreationIntent>
