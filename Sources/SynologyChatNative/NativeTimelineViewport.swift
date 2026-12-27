import AppKit
import SwiftUI

/// Markers retain no message content. The observer reports a single visible
/// post, so reconnect retention does not accumulate a second history cache.
struct NativeTimelineRowMarker:NSViewRepresentable {
    let postID:Int64
    let token:UUID
    func makeNSView(context:Context) -> Marker { let view = Marker();view.postID = postID;view.token = token;return view }
    func updateNSView(_ view:Marker,context:Context) { view.postID = postID;view.token = token }
    final class Marker:NSView {
        var postID:Int64 = 0
        var token = UUID()
        override init(frame:NSRect) { super.init(frame:frame);postsFrameChangedNotifications = true }
        required init?(coder:NSCoder) { super.init(coder:coder);postsFrameChangedNotifications = true }
        override func hitTest(_ point:NSPoint) -> NSView? { nil }
    }
}

struct NativeTimelineViewport:NSViewRepresentable {
#if DEBUG
    static var diagnostic = "No viewport report"
#endif
    let token:UUID
    enum RowAlignment {
        case top, center, latest, newMessages
        case reading(rowFraction: CGFloat, viewportFraction: CGFloat)
    }

    struct Navigation {
        let revision: UUID
        let target: Int64?
        let alignment: RowAlignment
        let isCurrent: () -> Bool
        var latestRevision: UUID? = nil
        var lastPostID: Int64? = nil
        var contextEndPostID: Int64? = nil
        var firstPostID: Int64? = nil
        var contains: (Int64) -> Bool = { _ in true }
        var postCount: Int = 0
        var maintainsAnchorDuringReflow = true
        var indexOfPost: (Int64) -> Int? = { _ in nil }
        let jump: (Int64, RowAlignment) -> Void
    }

    var paging: NativeTimelinePaging? = nil
    var model: NativeChatPreviewModel? = nil
    var inThread = false
    @Environment(\.isEnabled) private var isEnabled
    var navigation: Navigation? = nil
    var bottomChanged: ((Bool) -> Void)? = nil
    var changed: (Int64, Bool) -> Void

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: Observer, context: Context) {
        paging?.reader = view
        view.attachmentPaste.configure(model: model, inThread: inThread, enabled: isEnabled)
        view.paging = inThread ? nil : paging
        view.mainModel = inThread ? nil : model
        view.configure(token: token, navigation: navigation, bottomChanged: bottomChanged, changed: changed)
    }

    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.attachmentPaste.attach(to: nil) }

    final class Observer:NSView, NativeTimelinePageReader {
        fileprivate let attachmentPaste = NativeTimelineAttachmentPaste()
        func pageFromComposer(forward: Bool) -> Bool {
            guard let scroll = enclosingScrollView else { return false }
            cancelCorrection()
            readingAnchor = nil
            userScrolled = true
            let handled = NativeTimelinePaging.page(scroll, forward: forward)
            schedule()
            return handled
        }
        func handleReadingKey(_ event: NSEvent) -> Bool {
            guard let scroll = enclosingScrollView, NativeReadingKeys.areMeant(for: scroll, event) else { return false }
            switch event.keyCode {
            case 116: return pageFromComposer(forward: false)
            case 121: return pageFromComposer(forward: true)
            case 115, 119:
                cancelCorrection()
                readingAnchor = nil
                userScrolled = true
                let handled = NativeTimelinePaging.goToEdge(scroll, end: event.keyCode == 119)
                schedule()
                return handled
            default: return false
            }
        }
        private var readingKeys: NativeReadingKeys?

        private var token = UUID()
        private var changed:((Int64,Bool)->Void)?
        private weak var scroll:NSScrollView?
        private weak var document:NSView?
        private var observers:[NSObjectProtocol] = []
        private var scheduled = false
        private var lastID:Int64?
        private var lastBottom:Bool?
        private var bottomChanged: ((Bool) -> Void)?
        private var reportedBottom: Bool?
        private var navigation: Navigation?
        private var lastGeometry: (document: CGRect, visible: CGRect)?
        private var pendingResizeSeek: (document: CGRect, visible: CGRect)?
        private var readingFrames: [Int64: CGRect] = [:]
        private var readingAnchor: (id: Int64, alignment: RowAlignment)?
        private var correctionAnchor: (id: Int64, alignment: RowAlignment)?
        private var settledLayout: SettledLayout?
        /// A row SwiftUI was asked to center and has not been seen to reach yet.
        private var requestedJump: Int64?
        /// Such a jump landed after the row was aligned, so it needs one more look even past the deadline.
        private var landedLate = false
        private var lastVisibleCorrectionID: Int64?
        private var correction: DispatchWorkItem?
        private var userInputMonitor: Any?
        private var liveScrolling = false
        private var reachedContextEnd: Int64?
        fileprivate var paging: NativeTimelinePaging?
        /// Set only in the conversation itself. A thread loads further replies by button.
        fileprivate weak var mainModel: NativeChatPreviewModel?
        private let autoload = NativeHistoryAutoload()
        private var userScrolled = false
        /// Jumps can still arrive for a moment after a correction has finished.
        private var lastCorrection: TimeInterval = 0
        /// The document before an older page is laid out above the rows on screen.
        private var prepending: CGFloat?
        /// How many more times the layout pass that adds the page may put the message being read back in its place.
        private var prependedAlignments = 0
        /// Where the view stopped at an end that shows no message at all.
        private var emptyEnd: CGFloat?
        private var emptyEndCheck: DispatchWorkItem?
        private var emptyEndRepairs = 0

        func configure(token:UUID,navigation:Navigation? = nil,bottomChanged:((Bool)->Void)? = nil,changed:@escaping(Int64,Bool)->Void) {
            let newReader = self.token != token
            let newNavigation = self.navigation?.revision != navigation?.revision
            let previousFirst = self.navigation?.firstPostID
            let replacement = newReader || newNavigation || liveScrolling ? nil : replacementAnchor(in: navigation)
            if newReader || newNavigation || self.navigation?.postCount != navigation?.postCount
                || previousFirst != navigation?.firstPostID || self.navigation?.lastPostID != navigation?.lastPostID
                || self.navigation?.contextEndPostID != navigation?.contextEndPostID {
                // Report again for the new rows, even from the same position.
                lastID = nil; lastBottom = nil
                if self.navigation?.contextEndPostID != nil || navigation?.contextEndPostID != nil {
                    reachedContextEnd = nil
                    lastGeometry = nil
                }
                readingFrames.removeAll()
            }
            let latestChanged = navigation?.latestRevision != nil && self.navigation?.latestRevision != nil
                && self.navigation?.latestRevision != navigation?.latestRevision
            if self.bottomChanged == nil { reportedBottom = nil }
            self.bottomChanged = bottomChanged
            self.navigation = navigation
            self.changed = changed
            if newReader || newNavigation || latestChanged {
                cancelCorrection()
                lastGeometry = nil
                readingAnchor = nil
                if newReader { self.token = token; lastID = nil; lastBottom = nil; reportedBottom = nil }
                if latestChanged, let last = navigation?.lastPostID {
                    correct(last, alignment: .latest)
                } else if let navigation, let target = navigation.target {
                    correct(target, alignment: navigation.alignment)
                }
            } else if let replacement {
                correct(replacement.id, alignment: replacement.alignment)
            } else if let navigation, let previousFirst, navigation.firstPostID != previousFirst,
                      navigation.contains(previousFirst), let readingAnchor {
                // An older page was prepended in the same reader. Its new height
                // changes the absolute clip offset even before the rows are measured.
                correct(readingAnchor.id, alignment: readingAnchor.alignment)
                if case .latest = readingAnchor.alignment {} else if mainModel != nil { prepending = document?.bounds.height }
            }
            schedule()
        }

        private func replacementAnchor(in navigation: Navigation?) -> (id: Int64, alignment: RowAlignment)? {
            guard let navigation, let anchor = correctionAnchor ?? readingAnchor,
                  !navigation.contains(anchor.id) else { return nil }
            if case .latest = anchor.alignment {
                return navigation.lastPostID.map { ($0, .latest) }
            }
            guard let visible = lastGeometry?.visible, visible.height > 0 else { return nil }
            func distance(_ rect: CGRect) -> CGFloat {
                max(0, max(rect.minY - visible.midY, visible.midY - rect.maxY))
            }
            let nearest = readingFrames.sorted { lhs, rhs in
                let left = distance(lhs.value), right = distance(rhs.value)
                return left == right ? lhs.value.minY < rhs.value.minY : left < right
            }
            if let (id, rect) = nearest.first(where: {
                $0.value.intersection(visible).height >= min(20, $0.value.height) && navigation.contains($0.key)
            }) {
                let point = min(rect.maxY, max(rect.minY, visible.midY))
                return (id, .reading(rowFraction: (point - rect.minY) / rect.height,
                                     viewportFraction: (point - visible.minY) / visible.height))
            }
            // No readable row remains. Prefer the next message in the cached
            // reading order, even when document coordinates increase upwards.
            guard let document else { return nil }
            let successor = nearest.first {
                (document.isFlipped ? $0.value.midY > visible.midY : $0.value.midY < visible.midY)
                    && navigation.contains($0.key)
            }
            return (successor ?? nearest.first { navigation.contains($0.key) }).map { ($0.key, .top) }
        }

        private func visitMarkers(in view: NSView, document: NSView, _ body: (Int64, CGRect) -> Void) {
            guard !view.isHidden else { return }
            if let marker = view as? NativeTimelineRowMarker.Marker, marker.token == token {
                let rect = marker.convert(marker.bounds, to: document)
                if rect.height > 0 { body(marker.postID, rect) }
                return
            }
            for child in view.subviews { visitMarkers(in: child, document: document, body) }
        }

        private struct SettledLayout {
            let document: CGRect
            let visible: CGRect
            let samples: Int
        }

        private func correct(_ id: Int64, alignment: RowAlignment, afterResize: Bool = false) {
            settledLayout = nil
            scheduleCorrection(id, alignment: alignment, resizeIndex: afterResize ? navigation?.indexOfPost(id) : nil,
                               attempts: 8, probingEmptyEnd: false, immediately: afterResize, deadline: .now() + .milliseconds(350))
        }

        private func scheduleCorrection(_ id: Int64, alignment: RowAlignment, resizeIndex: Int?, attempts: Int,
                                        probingEmptyEnd: Bool, immediately: Bool = false, deadline: DispatchTime) {
            guard let navigation, navigation.isCurrent(), !liveScrolling else { cancelCorrection(); return }
            correctionAnchor = (id, alignment)
            correction?.cancel()
            if userInputMonitor == nil {
                userInputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown]) { [weak self] event in
                    if let self, let window = self.window, event.window === window { self.cancelCorrection() }
                    return event
                }
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                // Laying out a large page can use up all of the time, so the first few looks do not depend on it.
                let landedLate = self.landedLate
                self.landedLate = false
                guard DispatchTime.now() < deadline || attempts > 5 || landedLate, self.window != nil, self.navigation?.revision == navigation.revision, navigation.isCurrent(), navigation.contains(id),
                      let scroll = self.enclosingScrollView, let document = scroll.documentView,
                      scroll.documentVisibleRect.height > 0 else { self.cancelCorrection(); return }
                if let previous = self.lastGeometry, previous.visible.size != scroll.documentVisibleRect.size {
                    // A retry can fire before the coalesced resize notification. Let
                    // the new viewport own the jump rather than enqueueing it twice.
                    self.report()
                    return
                }
                if self.cancelAfterDirectScroll() { return }
                let previousLayout = self.settledLayout
                self.settledLayout = nil
                self.lastVisibleCorrectionID = nil
                self.pendingResizeSeek = nil
                var probing = probingEmptyEnd
                let settled = self.align(id, alignment: alignment, resizeIndex: resizeIndex, navigation: navigation, scroll: scroll,
                                         document: document, probingEmptyEnd: &probing)
                // The next resize can arrive before another idle viewport report.
                if settled {
                    self.readingAnchor = (id, alignment)
                    self.lastVisibleCorrectionID = id
                    let visible = scroll.documentVisibleRect
                    let unchanged = previousLayout?.document == document.bounds && previousLayout?.visible == visible
                    let count = unchanged ? (previousLayout?.samples ?? 0) + 1 : 1
                    self.settledLayout = SettledLayout(document: document.bounds, visible: visible, samples: count)
                }
                if self.settledLayout?.samples == 3 || attempts == 1 {
                    self.cancelCorrection()
                    self.schedule()
                } else {
                    self.scheduleCorrection(id, alignment: alignment, resizeIndex: resizeIndex, attempts: attempts - 1,
                                            probingEmptyEnd: probing, deadline: deadline)
                }
            }
            correction = work
            if immediately { work.perform() }
            else {
                // Recheck a missing reading row on the next frame. Once it is mounted,
                // allow the usual measurement interval between stability samples.
                let interval: Int
                switch alignment {
                case .latest: interval = 25
                default: interval = settledLayout == nil ? 16 : 25
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(interval), execute: work)
            }
        }

        // A lazy stack can revise its height after ScrollViewReader's first jump.
        // Align to the measured row as soon as SwiftUI mounts it.
        private func align(_ id: Int64, alignment: RowAlignment, resizeIndex: Int?, navigation: Navigation, scroll: NSScrollView,
                           document: NSView, probingEmptyEnd: inout Bool) -> Bool {
            let visible = scroll.documentVisibleRect
            var target: CGRect?
            var hasVisibleMessage = false
            visitMarkers(in: document, document: document) { other, rect in
                if id == other { target = rect }
                if rect.intersects(visible) { hasVisibleMessage = true }
            }
            let origin: CGFloat?
            switch alignment {
            case .latest:
                origin = document.isFlipped ? document.bounds.maxY - visible.height : document.bounds.minY
            case .top:
                origin = target.map { document.isFlipped ? $0.minY : $0.maxY - visible.height }
            case .newMessages:
                let inset = NativeTimelineNewMessagesDivider.messageInset
                origin = target.map { document.isFlipped ? $0.minY - inset : $0.maxY - visible.height + inset }
            case .center:
                origin = target.map { $0.midY - visible.height / 2 }
            case .reading(let rowFraction, let viewportFraction):
                origin = target.map { $0.minY + rowFraction * $0.height - viewportFraction * visible.height }
            }
            guard let origin else {
                if let resizeIndex, navigation.postCount > 0 {
                    seekResizeRow(id, at: resizeIndex, navigation: navigation, scroll: scroll, document: document)
                } else {
                    requestJump(id, alignment: alignment, navigation: navigation)
                }
                return false
            }
            let y = max(document.bounds.minY, min(document.bounds.maxY - visible.height, origin))
            if case .latest = alignment, target == nil, !hasVisibleMessage,
               probingEmptyEnd || abs(visible.minY - y) <= 1 {
                // Repeatedly returning to the same empty end cannot mount a row.
                // Move one screen farther into the history on each bounded retry.
                let inward = visible.minY + (document.isFlipped ? -visible.height : visible.height)
                let offset = max(document.bounds.minY, min(document.bounds.maxY - visible.height, inward))
                scroll.contentView.scroll(to: CGPoint(x: visible.minX, y: offset))
                scroll.reflectScrolledClipView(scroll.contentView)
                probingEmptyEnd = true
                return false
            }
            if probingEmptyEnd, target == nil, hasVisibleMessage {
                probingEmptyEnd = false
                requestJump(id, alignment: alignment, navigation: navigation)
                return false
            }
            probingEmptyEnd = false
            if abs(visible.minY - y) <= 1 {
                // The lazy stack may have reached its estimated end without
                // mounting the last message. Ask SwiftUI for the row itself.
                if target != nil { return true }
                requestJump(id, alignment: alignment, navigation: navigation)
                return false
            }
            scroll.contentView.scroll(to: CGPoint(x: visible.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            return target != nil && abs(scroll.documentVisibleRect.minY - y) <= 1
        }

        private func seekResizeRow(_ targetID: Int64, at targetIndex: Int, navigation: Navigation, scroll: NSScrollView, document: NSView) {
            // A view-ID jump can be delivered after the reader has scrolled away.
            // Move the clip synchronously until the actual row can be measured.
            let visible = scroll.documentVisibleRect
            let stride = document.bounds.height / CGFloat(navigation.postCount) * (document.isFlipped ? 1 : -1)
            let start = document.isFlipped ? document.bounds.minY : document.bounds.maxY
            var center = start + (CGFloat(targetIndex) + 0.5) * stride
            var nearestDistance = Int.max
            visitMarkers(in: document, document: document) { id, frame in
                guard let index = navigation.indexOfPost(id), index != targetIndex else { return }
                let distance = targetIndex - index
                if abs(distance) < nearestDistance {
                    nearestDistance = abs(distance)
                    // A tall image or code block can span several average rows.
                    // Start at its measured edge so the seek actually leaves it.
                    let forward = CGFloat(distance) * stride > 0
                    let edge = forward ? frame.maxY : frame.minY
                    if let oldTarget = readingFrames[targetID], let oldNeighbor = readingFrames[id] {
                        // Both edges were measured together before the resize. Their
                        // separation includes the actual intervening rows and spacing.
                        let oldEdge = forward ? oldNeighbor.maxY : oldNeighbor.minY
                        center = edge + (oldTarget.midY - oldEdge)
                        return
                    }
                    let between = CGFloat(nearestDistance - 1) * abs(stride)
                    let intoTarget = min(abs(stride), visible.height) / 2
                    center = edge + (forward ? 1 : -1) * (between + intoTarget)
                }
            }
            let y = max(document.bounds.minY, min(document.bounds.maxY - visible.height, center - visible.height / 2))
            if abs(visible.minY - y) > 1 {
                scroll.contentView.scroll(to: CGPoint(x: visible.minX, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            pendingResizeSeek = (document.bounds, scroll.documentVisibleRect)
        }

        @discardableResult
        private func requestJump(_ id: Int64, alignment: RowAlignment, navigation: Navigation) {
            requestedJump = id
            navigation.jump(id, alignment)
        }

        /// macOS 27 can deliver a requested jump after this observer has already aligned the row.
        /// That landing centers the row. It is not the reader scrolling away.
        private func absorbLateJump(to id: Int64, in document: NSView, visible: CGRect) -> Bool {
            var opening = false
            if case .newMessages? = correctionAnchor?.alignment { opening = true }
            guard requestedJump == id || opening else { return false }
            var centered = false
            visitMarkers(in: document, document: document) { other, rect in
                // An unread conversation first jumps to the row, which starts with the line, then leaves room above it.
                if other == id { centered = opening ? (-1...60).contains(document.isFlipped ? rect.minY - visible.minY : visible.maxY - rect.maxY)
                    : abs(rect.midY - visible.midY) <= 1 }
            }
            guard centered else { return false }
            requestedJump = nil
            settledLayout = nil
            landedLate = true
            return true
        }

        private func cancelAfterDirectScroll() -> Bool {
            // Accessibility and clip scrolling can move the viewport without a wheel event.
            // Observe the move before a later layout pass changes the document dimensions.
            guard let anchor = correctionAnchor, let document, let scroll else { return false }
            let visible = scroll.documentVisibleRect
            if absorbLateJump(to: anchor.id, in: document, visible: visible) { return false }
            let movedFromSettled = settledLayout.map {
                $0.document == document.bounds && $0.visible.size == visible.size && abs($0.visible.minY - visible.minY) > 1
            } ?? false
            // The row can already be on screen before the next alignment sample.
            // A whole-viewport scroll away from it also transfers control to the reader.
            if !movedFromSettled {
                let previousPosition = pendingResizeSeek ?? (lastVisibleCorrectionID == anchor.id ? lastGeometry : nil)
                guard let previous = previousPosition, previous.visible.size == visible.size, !previous.visible.intersects(visible),
                      previous.document.width == document.bounds.width else { return false }
                // A lazy stack can revise its estimated height in the same pass
                // that the clip is scrolled. Discount that displacement before
                // deciding whether the two viewports have moved entirely apart.
                let heightChange = abs(document.bounds.height - previous.document.height)
                if abs(visible.minY - previous.visible.minY) < visible.height + heightChange {
                    var rowStayedBehind = false
                    visitMarkers(in: document, document: document) { id, frame in
                        if id == anchor.id { rowStayedBehind = frame.intersects(previous.visible) && !frame.intersects(visible) }
                    }
                    guard rowStayedBehind else { return false }
                }
            }
            cancelCorrection()
            readingAnchor = nil
            schedule()
            return true
        }

        /// Follows the rows down in the same layout pass that adds a page above them, before the
        /// earlier messages can be shown in their place. The measured correction then finishes the job.
        private func followPrependedPage() {
            guard let height = prepending, let scroll, let document, document.isFlipped, document.bounds.height > height + 1 else { return }
            prepending = nil
            prependedAlignments = 8
            needsLayout = true
            let visible = scroll.documentVisibleRect
            let y = min(document.bounds.maxY - visible.height, visible.minY + document.bounds.height - height)
            scroll.contentView.scroll(to: CGPoint(x: visible.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        /// The change in document height also includes new estimates for rows that are not measured. Once
        /// the rows have their places, use those instead, still in the pass that adds the page.
        private func alignPrependedPage() {
            guard prependedAlignments > 0, let anchor = correctionAnchor, let navigation, let index = navigation.indexOfPost(anchor.id),
                  let scroll, let document else { return }
            prependedAlignments -= 1
            settledLayout = nil
            var probing = false
            _ = align(anchor.id, alignment: anchor.alignment, resizeIndex: index, navigation: navigation, scroll: scroll,
                      document: document, probingEmptyEnd: &probing)
            pendingResizeSeek = nil
        }

        /// A quick scroll can stop at an end that SwiftUI only estimated, with every row left above the view.
        /// Rows can also be a moment late, so only an end that stays empty moves back to the last message.
        private func repairEmptyEnd() {
            guard emptyEndCheck == nil, emptyEndRepairs < 3, !liveScrolling, correctionAnchor == nil,
                  let navigation, navigation.isCurrent(), let last = navigation.contextEndPostID ?? navigation.lastPostID,
                  let visible = scroll?.documentVisibleRect else { return }
            let check = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.emptyEndCheck = nil
                guard !self.liveScrolling, self.correctionAnchor == nil, self.emptyEnd == visible.minY,
                      let current = self.navigation, current.isCurrent(), current.contextEndPostID ?? current.lastPostID == last,
                      let scroll = self.scroll, let document = self.document, scroll.documentVisibleRect == visible else { self.schedule(); return }
                var empty = true
                self.visitMarkers(in: document, document: document) { id, rect in if id == last || rect.intersects(visible) { empty = false } }
                guard empty else { return }
                self.emptyEndRepairs += 1
                self.correct(last, alignment: .latest)
            }
            emptyEndCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: check)
        }

        private func cancelCorrection() {
            if correctionAnchor != nil { lastCorrection = ProcessInfo.processInfo.systemUptime }
            prepending = nil
            prependedAlignments = 0
            pendingResizeSeek = nil
            lastVisibleCorrectionID = nil
            settledLayout = nil
            requestedJump = nil
            landedLate = false
            correction?.cancel()
            correction = nil
            correctionAnchor = nil
            if let userInputMonitor { NSEvent.removeMonitor(userInputMonitor); self.userInputMonitor = nil }
        }
        override func hitTest(_ point:NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { cancelCorrection(); attachmentPaste.attach(to: nil) }
            readingKeys = window == nil ? nil : NativeReadingKeys { [weak self] in self?.handleReadingKey($0) == true }
            schedule()
        }
        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview();schedule() }
        override func layout() { super.layout();alignPrependedPage();schedule() }
        private func schedule() {
            guard !scheduled else { return };scheduled = true
            DispatchQueue.main.async { [weak self] in self?.scheduled = false;self?.report() }
        }
        @discardableResult
        private func followReflowedBottom() -> Bool {
            guard let scroll, let document, let previous = lastGeometry,
                  let navigation, navigation.maintainsAnchorDuringReflow, navigation.isCurrent() else { return false }
            let visible = scroll.documentVisibleRect
            guard visible.size == previous.visible.size, previous.document.height != document.bounds.height else { return false }

            // A later measurement can move the document edge while the clip is still
            // precisely at its former bottom. A scroll away takes precedence.
            let oldBottom = document.isFlipped ? max(previous.document.minY, previous.document.maxY - visible.height) : previous.document.minY
            let bottom = document.isFlipped ? max(document.bounds.minY, document.bounds.maxY - visible.height) : document.bounds.minY
            guard abs(visible.minY - oldBottom) <= 1, abs(visible.minY - bottom) > 1 else { return false }
            // A fast scroll can reach the estimated edge before the coalesced
            // viewport report replaces the previous reading anchor.
            let reachedEdge = correctionAnchor == nil && abs(previous.visible.minY - oldBottom) > 1
            if let end = navigation.contextEndPostID {
                guard correctionAnchor == nil, reachedEdge || reachedContextEnd == end else { return false }
                reachedContextEnd = end
            } else {
                guard let last = navigation.lastPostID else { return false }
                if !reachedEdge {
                    guard let anchor = correctionAnchor ?? readingAnchor, case .latest = anchor.alignment,
                          anchor.id == last else { return false }
                }
                readingAnchor = (last, .latest)
            }
            lastGeometry = (document.bounds, visible)
            scroll.contentView.scroll(to: CGPoint(x: visible.minX, y: bottom))
            scroll.reflectScrolledClipView(scroll.contentView)
            return true
        }
        private func report() {
            guard let candidate = enclosingScrollView,let document = candidate.documentView else { return }
            if window != nil { attachmentPaste.attach(to: candidate) }
            if scroll !== candidate || self.document !== document {
                observers.forEach(NotificationCenter.default.removeObserver);observers = []
                if scroll != nil || self.document != nil { cancelCorrection() }
                scroll = candidate;self.document = document;lastID = nil;lastBottom = nil
                lastGeometry = nil;readingAnchor = nil;liveScrolling = false;reportedBottom = nil
                autoload.attach(to: candidate)
                readingFrames.removeAll()
                candidate.contentView.postsBoundsChangedNotifications = true
                candidate.contentView.postsFrameChangedNotifications = true
                document.postsFrameChangedNotifications = true
                for (name,object) in [(NSView.boundsDidChangeNotification,candidate.contentView),
                                      (NSView.frameDidChangeNotification,candidate.contentView)] {
                    observers.append(NotificationCenter.default.addObserver(forName:name,object:object,queue:.main) { [weak self] _ in
                        if let self, let anchor = self.correctionAnchor {
                            // Latest follows SwiftUI's changing document edge during resize.
                            // Its existing deferred check distinguishes movement after layout.
                            switch anchor.alignment {
                            case .latest: break
                            default: self.cancelAfterDirectScroll()
                            }
                        }
                        self?.schedule()
                    })
                }
                observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                                         object: document, queue: .main) { [weak self] _ in
                    // The current layout pass can be displayed before the next main-queue report.
                    if self?.followReflowedBottom() != true { self?.followPrependedPage() }
                    self?.schedule()
                })
                observers.append(NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification,
                                                                         object: candidate, queue: .main) { [weak self] _ in
                    self?.liveScrolling = true
                    self?.cancelCorrection()
                })
                // AppKit can also deliver individual scrolls with no start/end pair.
                observers.append(NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification,
                                                                         object: candidate, queue: .main) { [weak self] _ in
                    self?.cancelCorrection()
                    self?.userScrolled = true
                    self?.emptyEndRepairs = 0
                })
                observers.append(NotificationCenter.default.addObserver(forName:NSScrollView.didEndLiveScrollNotification, object:candidate, queue:.main) { [weak self] _ in self?.liveScrolling = false;self?.schedule() })
                // Lazy rows can move after the clip-view notification without
                // changing the document size. Re-read their settled geometry.
                observers.append(NotificationCenter.default.addObserver(forName:NSView.frameDidChangeNotification,object:nil,queue:.main) { [weak self] notification in
                    guard let self,let marker = notification.object as? NativeTimelineRowMarker.Marker,
                          marker.token == self.token else { return }
                    if self.prependedAlignments > 0 { self.needsLayout = true }
                    self.schedule()
                })
            }
            let visible = candidate.documentVisibleRect
            guard visible.height > 0 else { return }
            if followReflowedBottom() { schedule(); return }
            let previous = lastGeometry
            if let end = navigation?.contextEndPostID, correctionAnchor == nil, let previous,
               previous.document == document.bounds, previous.visible.size == visible.size,
               previous.visible.origin != visible.origin {
                let edge = document.isFlipped ? document.bounds.maxY - visible.height : document.bounds.minY
                reachedContextEnd = abs(visible.minY - edge) <= 1 ? end : nil
            }
            lastGeometry = (document.bounds, visible)
            if correctionAnchor == nil, let previous, previous.visible.size == visible.size {
                // Keyboard and accessibility scrolling send no scroll notification. A layout pass that
                // resizes the document, or the end of a jump, can move the view by itself.
                let direct = previous.document == document.bounds && ProcessInfo.processInfo.systemUptime - lastCorrection > 0.5
                if userScrolled || direct { autoload.moved(from: previous.visible, to: visible, flipped: document.isFlipped) }
                userScrolled = false
            }
            if let previous, let anchor = correctionAnchor ?? readingAnchor, !liveScrolling {
                if previous.visible.size != visible.size, navigation?.maintainsAnchorDuringReflow == true {
                    correct(anchor.id, alignment: anchor.alignment, afterResize: true)
                    schedule()
                    return
                }
            }
            lastVisibleCorrectionID = nil
            var first:(id:Int64,position:CGFloat)?
            var center: (id: Int64, rect: CGRect, distance: CGFloat)?
            // Keep one bounded snapshot from a layout that contains the reading row.
            var nearbyFrames: [Int64: CGRect] = [:]
            let neighborhood = visible.insetBy(dx: 0, dy: -4 * visible.height)
#if DEBUG
            var geometry:[String] = []
#endif
            visitMarkers(in: document, document: document) { id, rect in
                if navigation != nil, nearbyFrames.count < 32, rect.intersects(neighborhood) {
                    nearbyFrames[id] = rect
                }
#if DEBUG
                geometry.append("\(id):\(Int(rect.minY))..\(Int(rect.maxY))")
#endif
                guard rect.intersection(visible).height >= min(20,rect.height) else { return }
                if id == correctionAnchor?.id { lastVisibleCorrectionID = id }
                let position = document.isFlipped ? rect.minY : -rect.maxY
                if first == nil || position < first!.position { first = (id,position) }
                let distance = max(0, max(rect.minY - visible.midY, visible.midY - rect.maxY))
                if center.map({ distance < $0.distance }) ?? true { center = (id,rect,distance) }
            }
            if center != nil, correctionAnchor == nil || lastVisibleCorrectionID != nil {
                readingFrames = nearbyFrames
            }
            if let seek = pendingResizeSeek, let retry = correction,
               lastVisibleCorrectionID != nil || (center != nil && seek.document != document.bounds) {
                // The stack may remeasure the same rows under the new clip.
                // Use this layout now, while the resize still owns the scroll.
                retry.perform()
                return
            }
            let bottom = NativeScrollVisibility.isAtBottom(content:document.bounds,visible:visible,flipped:document.isFlipped)
            if bottom != reportedBottom {
                reportedBottom = bottom
                bottomChanged?(bottom)
            }
            if correction == nil, let center, navigation != nil {
                let point = min(center.rect.maxY, max(center.rect.minY, visible.midY))
                let atLatest = bottom && navigation?.contextEndPostID == nil
                readingAnchor = (atLatest ? navigation?.lastPostID ?? center.id : center.id, atLatest ? .latest : .reading(rowFraction: (point - center.rect.minY) / center.rect.height,
                                                     viewportFraction: (point - visible.minY) / visible.height))
            }
#if DEBUG
            NativeTimelineViewport.diagnostic = "doc \(Int(document.bounds.minY))..\(Int(document.bounds.maxY)); clip \(Int(visible.minY))..\(Int(visible.maxY)); flipped \(document.isFlipped); " + geometry.joined(separator:" ")
#endif
            if let mainModel, first != nil || correctionAnchor == nil {
                let messageTop = first.map { document.isFlipped ? $0.position - visible.minY : visible.maxY + $0.position }
                paging?.date.show(first?.id, messageTop: messageTop ?? 0, model: mainModel, reader: token)
            }
            guard let first else {
                // The end can move away again while the view stays where it stopped.
                if bottom { emptyEnd = visible.minY } else if emptyEnd != visible.minY { emptyEnd = nil }
                if emptyEnd != nil { repairEmptyEnd() }
                return
            }
            emptyEnd = nil; emptyEndRepairs = 0
            if first.id != lastID || bottom != lastBottom {
                lastID = first.id;lastBottom = bottom;changed?(first.id,bottom)
            }
            if correctionAnchor == nil, let mainModel, navigation?.postCount == mainModel.posts.count {
                autoload.settled(model: mainModel, reader: token, content: document.bounds, visible: visible, flipped: document.isFlipped)
            }
        }
        deinit {
            if let userInputMonitor { NSEvent.removeMonitor(userInputMonitor) }
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}
