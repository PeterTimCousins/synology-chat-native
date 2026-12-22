import AppKit

/// Asks for the next page when somebody scrolls close to the end of the messages loaded so far.
/// Every main reader owns one. A thread keeps its buttons, as in the official client.
@MainActor final class NativeHistoryAutoload {
    static let distance: CGFloat = 200
    /// Very short messages can leave a window unfilled. Filling it is not open-ended.
    static let fillLimit = 5
    private weak var scroll: NSScrollView?
    private var tokens: [NSObjectProtocol] = []
    private var gesture = false
    private var gestureLoaded = false
    /// Set by movements of the reader's own, and used up by the next settled layout. Reaching an
    /// end can spring back a little before the rows there are measured, so both can be true.
    private var movedUp = false, movedDown = false
    private var reader: UUID?
    private var fills = 0
    private var fillBoundary: Int64?

    func attach(to newScroll: NSScrollView?) {
        guard scroll !== newScroll else { return }
        tokens.forEach(NotificationCenter.default.removeObserver); tokens = []
        scroll = newScroll; gesture = false; gestureLoaded = false; movedUp = false; movedDown = false
        guard let newScroll else { return }
        for (name, starts) in [(NSScrollView.willStartLiveScrollNotification, true), (NSScrollView.didEndLiveScrollNotification, false)] {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: newScroll, queue: .main) { [weak self] _ in
                self?.gesture = starts
                if starts { self?.gestureLoaded = false }
            })
        }
    }

    /// Only the person reading moves the timeline through here. Jumps and layout corrections do not.
    func moved(from old: CGRect, to new: CGRect, flipped: Bool) {
        let distance = new.minY - old.minY
        guard distance.isFinite, abs(distance) > 0.5 else { return }
        if (distance > 0) == flipped { movedDown = true } else { movedUp = true }
    }

    /// The rows on screen are measured and no jump is under way.
    func settled(model: NativeChatPreviewModel, reader token: UUID, content: CGRect, visible: CGRect, flipped: Bool) {
        let up = movedUp, down = movedDown
        movedUp = false; movedDown = false
        guard token == model.historyViewportToken, visible.height > 0, let first = model.posts.first?.id, let last = model.posts.last?.id else { return }
        if reader != token { reader = token; fills = 0; fillBoundary = nil }
        let newer: Bool
        if content.height <= visible.height + 1 {
            newer = model.canLoadHistoryWhileScrolling(newer: true)
            guard fills < Self.fillLimit, fillBoundary != (newer ? last : first), model.canLoadHistoryWhileScrolling(newer: newer) else { return }
            fills += 1; fillBoundary = newer ? last : first
        } else {
            guard !(gesture && gestureLoaded) else { return }
            let above = visible.minY - content.minY, below = content.maxY - visible.maxY
            newer = down && (flipped ? below : above) <= Self.distance && model.canLoadHistoryWhileScrolling(newer: true)
            guard newer || (up && (flipped ? above : below) <= Self.distance && model.canLoadHistoryWhileScrolling(newer: false)) else { return }
        }
        gestureLoaded = gesture
        Task { [weak model] in await model?.loadHistoryWhileScrolling(newer: newer) { [weak self] in await self?.still() } }
    }

    /// An older page moves everything below it, so it waits for the scroll bar or trackpad to be released.
    private func still() async {
        for _ in 0..<200 where gesture && scroll?.window != nil {
            guard (try? await Task.sleep(nanoseconds: 50_000_000)) != nil else { return }
        }
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}
