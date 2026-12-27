import SwiftUI

struct NativeLatestReplyKey: Hashable {
    let account: Int
    let encryption: Int
    let reader: UUID
    let channel: Int64
    let root: Int64
    let count: Int
    let lastCommentAt: Double?
}

/// Both viewport hosts can ask for a row during layout. Share the one-reply read,
/// and keep only the metadata needed to draw the summary when a row scrolls back.
@MainActor final class NativeLatestReplyCache {
    private struct Pending {
        let id: UUID
        let task: Task<ChatLatestReply?, Never>
    }
    private var pending: [NativeLatestReplyKey: Pending] = [:]
    private var values: [NativeLatestReplyKey: ChatLatestReply] = [:]

    func read(_ key: NativeLatestReplyKey, load: @escaping @MainActor () async throws -> ChatLatestReply?) async -> ChatLatestReply? {
        if let value = values[key] { return value }
        if let existing = pending[key] { return await existing.task.value }
        let id = UUID()
        let task = Task<ChatLatestReply?, Never> {
            let value = try? await load()
            guard !Task.isCancelled, pending[key]?.id == id else { return nil }
            pending[key] = nil
            if let value {
                if values.count >= 256, let first = values.keys.first { values[first] = nil }
                values[key] = value
            }
            return value
        }
        pending[key] = Pending(id: id, task: task)
        return await task.value
    }

    func invalidate(channel: Int64, root: Int64) {
        for key in pending.keys.filter({ $0.channel == channel && $0.root == root }) {
            pending.removeValue(forKey: key)?.task.cancel()
        }
        values = values.filter { $0.key.channel != channel || $0.key.root != root }
    }

    func clear() {
        for request in pending.values { request.task.cancel() }
        pending.removeAll()
        values.removeAll()
    }
}

struct NativeThreadSummary: View {
    @ObservedObject var model: NativeChatPreviewModel
    let post: ChatPost
    let open: () -> Void

    private struct Lookup: Equatable {
        let key: NativeLatestReplyKey?
        let change: UUID
    }
    private func belongs(_ known: NativeLatestReplyKey?, to key: NativeLatestReplyKey?) -> Bool {
        guard let known, let key else { return false }
        return known.account == key.account && known.encryption == key.encryption && known.channel == key.channel && known.root == key.root
    }
    @State private var change = UUID()
    @State private var loaded: Lookup?
    @State private var latest: ChatLatestReply?

    var body: some View {
        let lookup = Lookup(key: model.latestReplyKey(for: post), change: change)
        // The last known reply stays while a newer one is being read.
        let reply = belongs(loaded?.key, to: lookup.key) ? latest.flatMap { model.deletedPostIDs.contains($0.post_id) ? nil : $0 } : nil
        let author = reply.map { model.authorLabel($0.creator_id) }
        let description = reply.flatMap { value in author.map { model.latestReplyDescription(author: $0, date: value.date) } }
        HStack(spacing: 6) {
            if let reply, let author, let description {
                NativeUserAvatar(avatars: model.avatars, user: model.directoryUser(reply.creator_id),
                                 name: model.names[reply.creator_id] ?? author, size: 18)
                Text(verbatim: description).font(.caption).foregroundColor(NativeChatColors.muted)
                    .lineLimit(2).accessibilityHidden(true)
                Divider().frame(height: 12).accessibilityHidden(true)
            }
            NativeReplyCountButton(count: Int64(post.comment_count ?? 0), latestReply: description, unread: model.unreadReplyCount(in: post), openThread: open)
                .fixedSize().disabled(model.isEditingMessage)
        }
        .padding(.vertical, 2)
        .task(id: lookup) {
            guard let key = lookup.key else { latest = nil; loaded = nil; return }
            if !belongs(loaded?.key, to: key) { latest = nil }
            // The reply count promises a reply, so an empty answer is asked for again a few times.
            for delay: UInt64 in [0, 5, 20] {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                guard !Task.isCancelled else { return }
                let value = await model.latestReply(for: post, key: key)
                guard !Task.isCancelled else { return }
                loaded = lookup
                if let value { latest = value; return }
            }
            latest = nil
        }
        .onReceive(model.threadListChanges) { event in
            if event.channelID == post.channel_id, event.threadID == post.id { change = UUID() }
        }
    }
}
