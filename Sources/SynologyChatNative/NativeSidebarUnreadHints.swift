import AppKit
import SwiftUI

/// Points to conversations with a badge that are scrolled out of the sidebar.
enum NativeSidebarUnread {
    enum Row: Equatable {
        case header(ChatSidebarGroup, firstUnread: Int64?, lastUnread: Int64?, collapsed: Bool)
        case channel(Int64, unread: Bool)
        var needsHint: Bool {
            switch self {
            case let .header(_, first, _, collapsed): return collapsed && first != nil
            case let .channel(_, unread): return unread
            }
        }
    }
    struct Hints: Equatable { var above: Int?; var below: Int? }

    /// One entry per table row: each header, then its conversations unless the group is collapsed.
    static func rows(_ sections: [ChatSidebarSection], collapsed: Set<ChatSidebarGroup>) -> [Row] {
        sections.flatMap { section -> [Row] in
            let unread = section.channels.filter { $0.badgeUnreadCount > 0 }, closed = collapsed.contains(section.group)
            return [.header(section.group, firstUnread: unread.first?.id, lastUnread: unread.last?.id, collapsed: closed)]
                + (closed ? [] : section.channels.map { .channel($0.id, unread: $0.badgeUnreadCount > 0) })
        }
    }
    /// The nearest hidden row in each direction, matching the official client.
    static func hints(_ rows: [Row], visible: Range<Int>) -> Hints {
        guard visible.lowerBound >= 0, visible.upperBound <= rows.count else { return Hints() }
        return Hints(above: rows[..<visible.lowerBound].lastIndex(where: \.needsHint), below: rows[visible.upperBound...].firstIndex(where: \.needsHint))
    }
}

struct NativeSidebarUnreadHints: View {
    let rows: [NativeSidebarUnread.Row]
    let expand: (ChatSidebarGroup) -> Void
    var chooseOpenRow: () -> Void = {}
    @StateObject private var scroller: NativeSidebarScroller
    init(rows: [NativeSidebarUnread.Row], scroller: NativeSidebarScroller? = nil, chooseOpenRow: @escaping () -> Void = {}, expand: @escaping (ChatSidebarGroup) -> Void) {
        self.rows = rows; self.expand = expand; self.chooseOpenRow = chooseOpenRow; _scroller = StateObject(wrappedValue: scroller ?? NativeSidebarScroller())
    }

    var body: some View {
        ZStack {
            NativeSidebarScrollProbe(scroller: scroller, rows: rows).allowsHitTesting(false).accessibilityHidden(true)
                .onAppear { scroller.watchClicks(chooseOpenRow) }.onDisappear { scroller.stopWatchingClicks() }
            VStack {
                if scroller.hints.above != nil { button("Unread mentions above", image: "arrow.up") { scroller.reveal(above: true, expand: expand) } }
                Spacer(minLength: 0)
                if scroller.hints.below != nil { button("Unread mentions below", image: "arrow.down") { scroller.reveal(above: false, expand: expand) } }
            }.padding(.vertical, 6)
        }
    }
    private func button(_ label: LocalizedStringKey, image: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Unread mentions", systemImage: image).font(.system(size: 11, weight: .semibold)).foregroundColor(NativeChatColors.sidebar)
                .padding(.horizontal, 12).padding(.vertical, 5).background(NativeChatColors.unread).clipShape(Capsule()).contentShape(Capsule())
        }.buttonStyle(.plain).shadow(radius: 2, y: 1).accessibilityLabel(Text(label)).help(Text(label))
    }
}

/// SwiftUI on macOS 13 cannot report which List rows are on screen, so this reads the table behind it.
@MainActor final class NativeSidebarScroller: ObservableObject {
    @Published private(set) var hints = NativeSidebarUnread.Hints()
    private(set) weak var table: NSTableView?
    private var rows: [NativeSidebarUnread.Row] = []
    private var pending: Int64?
    private var observers: [NSObjectProtocol] = []
    private var clicks: Any?
    deinit { observers.forEach(NotificationCenter.default.removeObserver); if let clicks { NSEvent.removeMonitor(clicks) } }

    /// A List does not report a click on the row that is selected already, but takes the keyboard for it.
    func watchClicks(_ chooseOpenRow: @escaping () -> Void) {
        stopWatchingClicks()
        clicks = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if self?.isOpenRow(at: event.locationInWindow, in: event.window) == true {
                // After the table has taken the keyboard, and the box that had it has said so.
                DispatchQueue.main.async { DispatchQueue.main.async(execute: chooseOpenRow) }
            }
            return event
        }
    }
    func stopWatchingClicks() { if let clicks { NSEvent.removeMonitor(clicks) }; clicks = nil }
    func isOpenRow(at point: NSPoint, in window: NSWindow?) -> Bool {
        guard let table, let window, table.window === window, window.attachedSheet == nil else { return false }
        let place = table.convert(point, from: nil), row = table.row(at: place)
        return row >= 0 && row == table.selectedRow && table.visibleRect.contains(place)
    }

    func update(_ rows: [NativeSidebarUnread.Row], probe: NSView) {
        self.rows = rows
        // The table applies its new rows after this SwiftUI update has finished.
        DispatchQueue.main.async { [weak self, weak probe] in
            guard let self, let probe else { return }
            self.attach(probe); self.refresh()
        }
    }
    private func attach(_ probe: NSView) {
        if let table, table.window != nil, table.window === probe.window { return }
        observers.forEach(NotificationCenter.default.removeObserver); observers = []; table = nil
        guard let root = probe.window?.contentView, probe.bounds.width > 1, probe.bounds.height > 1,
              let found = Self.table(in: root, matching: probe.convert(probe.bounds, to: nil)), let scroll = found.enclosingScrollView else { return }
        table = found
        // A heading that stays at the top also draws a line across the sidebar.
        found.floatsGroupRows = false
        scroll.contentView.postsBoundsChangedNotifications = true; scroll.contentView.postsFrameChangedNotifications = true; found.postsFrameChangedNotifications = true
        let changes: [(Notification.Name, NSView)] = [(NSView.boundsDidChangeNotification, scroll.contentView), (NSView.frameDidChangeNotification, scroll.contentView), (NSView.frameDidChangeNotification, found)]
        observers = changes.map { name, view in
            NotificationCenter.default.addObserver(forName: name, object: view, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { self?.refresh() }
            }
        }
    }
    /// Other tables share this window, so the frame has to match the sidebar's own.
    private static func table(in view: NSView, matching frame: NSRect) -> NSTableView? {
        if let table = view as? NSTableView, let scroll = table.enclosingScrollView {
            let other = scroll.convert(scroll.bounds, to: nil)
            return abs(other.minX - frame.minX) < 2 && abs(other.minY - frame.minY) < 2 && abs(other.width - frame.width) < 2 && abs(other.height - frame.height) < 2 ? table : nil
        }
        for child in view.subviews { if let found = table(in: child, matching: frame) { return found } }
        return nil
    }
    func refresh() {
        var next = NativeSidebarUnread.Hints()
        // Rows can briefly differ while the table catches up. Show nothing until they agree.
        if let table, let scroll = table.enclosingScrollView, table.numberOfRows == rows.count, !rows.isEmpty {
            if let pending, let index = rows.firstIndex(where: { if case .channel(pending, _) = $0 { return true }; return false }) { self.pending = nil; center(index) }
            let screen = scroll.documentVisibleRect
            let shown = (0..<rows.count).filter { let middle = table.rect(ofRow: $0).midY; return middle >= screen.minY && middle <= screen.maxY }
            if let first = shown.first, let last = shown.last { next = NativeSidebarUnread.hints(rows, visible: first..<last + 1) }
        }
        if next != hints { hints = next }
    }
    func reveal(above: Bool, expand: (ChatSidebarGroup) -> Void) {
        guard let index = above ? hints.above : hints.below, rows.indices.contains(index) else { return }
        switch rows[index] {
        case .channel: center(index)
        case let .header(group, first, last, _): pending = above ? last : first; expand(group)
        }
        refresh()
    }
    private func center(_ index: Int) {
        guard let table, let scroll = table.enclosingScrollView, index < table.numberOfRows else { return }
        let height = scroll.contentView.bounds.height, limit = max(0, table.bounds.height - height)
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: min(limit, max(0, table.rect(ofRow: index).midY - height / 2))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

private struct NativeSidebarScrollProbe: NSViewRepresentable {
    let scroller: NativeSidebarScroller
    let rows: [NativeSidebarUnread.Row]
    final class Probe: NSView {
        var changed: (() -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); changed?() }
        override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); changed?() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.changed = { [weak view, weak scroller, rows] in if let view { scroller?.update(rows, probe: view) } }
        scroller.update(rows, probe: view)
    }
}
