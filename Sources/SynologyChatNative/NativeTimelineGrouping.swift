import Foundation

/// Presentation only: never merge post identities, action state or read receipts.
/// The caller supplies the calendar used by its visible date labels.
enum NativeTimelineGrouping {
    static func isContinuation(_ post: ChatPost, after previous: ChatPost?, calendar: Calendar) -> Bool {
        guard let previous, previous.id != post.id,
              eligible(previous), eligible(post),
              previous.displayAuthorID == post.displayAuthorID,
              previous.channel_id == post.channel_id,
              threadContext(previous) == threadContext(post) else { return false }
        let interval = post.create_at - previous.create_at
        return interval >= 0 && interval <= 5 * 60 * 1_000 && calendar.isDate(previous.date, inSameDayAs: post.date)
    }

    private static func threadContext(_ post: ChatPost) -> Int64? { post.isReply ? post.thread_id : nil }

    private static func eligible(_ post: ChatPost) -> Bool {
        guard post.id > 0, post.channel_id > 0, post.displayAuthorID > 0,
              post.create_at.isFinite, post.create_at > 0,
              (post.delete_at ?? 0) == 0,
              ["normal", "file", "vote", "sticker"].contains(post.type),
              post.system_props == nil, post.props?.forward == nil,
              post.props?.encrypted != true,
              post.props?.attachments?.isEmpty != false else { return false }
        if post.type == "normal" && post.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        // Links, quotes, code, polls and stickers stay under one heading, as in the official client.
        return post.type != "file" || post.file_props != nil
    }
}
