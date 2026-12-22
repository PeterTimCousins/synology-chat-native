import Foundation

/// The people the conversation list names for one conversation. The official client titles
/// direct conversations from this array, but the server's answer was never observed here, so an
/// absent or unexpected value counts as unknown and must not make the whole list unreadable.
struct ChatListedMembers: Decodable, Hashable {
    let ids: [Int64]?
    init(from decoder: Decoder) throws {
        ids = try? decoder.singleValueContainer().decode([Int64].self)
    }
}

extension ChatChannel {
    /// The members from the conversation list, or nil when they must be read for this conversation.
    func listedMembers(including owner: Int64?) -> [Int64]? {
        guard type == "anonymous", let owner, let ids = members?.ids, ids.contains(owner),
              ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count,
              total_member_count.map({ $0 == ids.count }) ?? (ids.count > 1) else { return nil }
        return ids.sorted()
    }
}
