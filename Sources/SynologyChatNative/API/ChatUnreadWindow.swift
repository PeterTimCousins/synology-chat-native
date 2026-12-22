import Foundation

/// The messages on either side of the reader's last visit, read by time because no message is known yet.
struct ChatUnreadWindow {
    static let pageSize = 30
    let posts: [ChatPost]
    let firstUnreadID: Int64
    let hasEarlier: Bool
    let hasLater: Bool

    /// Nil when the page does not show where the reader stopped. The latest page is loaded instead.
    /// `unread` is the server's own count, when it was counted from the same moment.
    init?(posts: [ChatPost], viewedAt: Double, userID: Int64?, unread: Int?) {
        // An exact match on the time is returned as well as the full page on each side.
        guard posts.count <= Self.pageSize * 2 + 1, posts.allSatisfy({ $0.create_at.isFinite }) else { return nil }
        let seen = posts.filter { $0.create_at <= viewedAt }, later = posts.filter { $0.create_at > viewedAt }
        guard let first = later.first(where: { $0.displayAuthorID != userID }) else { return nil }
        // A full page of newer messages alone cannot prove that nothing came before them.
        guard !seen.isEmpty || later.count < Self.pageSize else { return nil }
        self.posts = posts
        firstUnreadID = first.id
        // Exactly one page can also be the plain latest page, which says nothing about earlier history.
        hasEarlier = seen.count >= Self.pageSize || posts.count == Self.pageSize
        hasLater = later.count >= Self.pageSize || later.count < (unread ?? 0)
    }
}

extension ChatAPIClient {
    func posts(channelID: Int64, aroundViewTime viewedAt: Int64) async throws -> [ChatPost] {
        guard channelID > 0, viewedAt > 0 else { throw ChatAPIError.invalidResponse }
        let count = ChatParameter.integer(Int64(ChatUnreadWindow.pageSize))
        let page: PostList = try await perform(requestForCall(api: "SYNO.Chat.Post", method: "list", version: 5,
            parameters: ["channel_id": .integer(channelID), "create_at": .integer(viewedAt), "prev_count": count, "next_count": count]))
        return try ChatHistoryWindow.validated(page.posts, channelID: channelID)
    }
}
