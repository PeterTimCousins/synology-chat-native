import Foundation

/// Finds the first unread message in the open conversation.
///
/// The server's last-viewed time marks the boundary when a conversation opens. Reading at the
/// bottom keeps the divider where it is, so scrolling back still shows where the new messages
/// began. The boundary moves only when somebody else posts after the reader has looked away.
struct ChatNewMessagesDivider: Equatable {
    struct Message: Equatable {
        let id: Int64
        let time: Double
        let isOwn: Bool
    }

    private(set) var postID: Int64?
    private var boundary: Double?
    /// The unread messages begin before the loaded page.
    private var beginsEarlier = false
    private(set) var readThrough: Double?
    /// Later messages have not been in front of the reader.
    var seenThrough: Double? { [boundary, readThrough].compactMap { $0 }.max() }

    init() {}

    init(lastViewed: Double?) {
        guard let lastViewed, lastViewed.isFinite, lastViewed > 0 else { return }
        boundary = lastViewed
    }

    /// Starts again at a time the reader is known to have reached, before that page is shown.
    mutating func reopen(at time: Double) {
        self = .init(lastViewed: time)
        readThrough = boundary
    }

    /// `messages` are in timeline order. `hasEarlier` means the page may start after the boundary.
    mutating func update(_ messages: [Message], hasEarlier: Bool, reading: Bool) {
        let latest = messages.map(\.time).filter(\.isFinite).max()
        if reading, let latest {
            // Messages arriving in front of the reader are not new. A boundary above the loaded
            // page stays, so loading earlier messages still finds where the unread ones began.
            if postID == nil, !beginsEarlier { boundary = max(boundary ?? latest, latest) }
            readThrough = max(readThrough ?? latest, latest)
        } else if let readThrough, readThrough > boundary ?? 0,
                  messages.contains(where: { !$0.isOwn && $0.time > readThrough }) {
            boundary = readThrough
        }
        guard let boundary, let first = messages.first, !hasEarlier || first.time <= boundary else {
            postID = nil
            beginsEarlier = boundary != nil && !messages.isEmpty
            return
        }
        beginsEarlier = false
        postID = messages.first { !$0.isOwn && $0.time > boundary }?.id
    }
}
