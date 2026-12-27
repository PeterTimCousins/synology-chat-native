import Foundation

/// A notification still listed in Notification Center.
struct ChatDeliveredNotification {
    let identifier: String
    let userInfo: [AnyHashable: Any]
    let date: Date
}

/// Compares each fresh conversation list with the last one, so notifications can
/// be cleared after their messages were read here or on another device.
struct ChatNotificationReadReview {
    private struct State: Equatable {
        let unread: Int
        let viewedThrough: Double
        let threads: Set<Int64>
        init(_ channel: ChatChannel) {
            unread = max(0, channel.unread)
            viewedThrough = channel.last_view_at.flatMap { $0.isFinite ? $0 : nil } ?? 0
            threads = Set((channel.unread_thread ?? [:]).filter { $0.value > 0 }.keys.compactMap { Int64($0) })
        }
    }
    struct Update {
        /// Nothing unread: every message up to this server time has been read.
        fileprivate(set) var viewedThrough: [Int64: Double] = [:]
        /// Unread before, read now.
        fileprivate(set) var cleared: Set<Int64> = []
        fileprivate(set) var clearedThreads: Set<Int64> = []
        /// A message that arrived while the list was loading may not be counted in it.
        fileprivate let requestedAt: Date
        /// Set when a conversation may have gone. Nobody can open messages of one that is no longer listed.
        fileprivate(set) var listed: Set<Int64>?
        var isEmpty: Bool { viewedThrough.isEmpty && cleared.isEmpty && clearedThreads.isEmpty && listed == nil }

        func covers(_ item: ChatDeliveredNotification, scope: String) -> Bool {
            guard item.identifier.hasPrefix("native-api:"), let destination = ChatNotificationDestination(userInfo: item.userInfo),
                  destination.accountScope == scope else { return false }
            if let listed, !listed.contains(destination.channelID) { return item.date < requestedAt }
            if let thread = destination.threadID { return clearedThreads.contains(thread) && item.date < requestedAt }
            if let posted = (item.userInfo["nativePostTime"] as? String).flatMap(Double.init), posted > 0,
               let viewed = viewedThrough[destination.channelID], posted <= viewed { return true }
            return cleared.contains(destination.channelID) && item.date < requestedAt
        }
    }
    private var known: [Int64: State] = [:]
    private var threadReadAt: [Int64: Date] = [:]

    /// The thread went from unread to read in a list requested after `date`.
    func threadWasRead(_ id: Int64, after date: Date) -> Bool { threadReadAt[id].map { $0 > date } ?? false }

    mutating func update(_ channels: [ChatChannel], requestedAt: Date) -> Update {
        let current = Dictionary(channels.map { ($0.id, State($0)) }, uniquingKeysWith: { first, _ in first })
        var result = Update(requestedAt: requestedAt)
        if !current.isEmpty, known.isEmpty || known.keys.contains(where: { current[$0] == nil }) { result.listed = Set(current.keys) }
        for (id, state) in current where known[id] != state {
            if state.unread == 0 && state.viewedThrough > 0 { result.viewedThrough[id] = state.viewedThrough }
            guard let old = known[id] else { continue }
            if old.unread > 0 && state.unread == 0 { result.cleared.insert(id) }
            result.clearedThreads.formUnion(old.threads.subtracting(state.threads))
        }
        known = current
        for thread in result.clearedThreads { threadReadAt[thread] = requestedAt }
        return result
    }
}
