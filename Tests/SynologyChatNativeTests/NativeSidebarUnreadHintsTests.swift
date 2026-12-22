import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeSidebarUnreadHintsTests: XCTestCase {
    private func channel(_ id: Int, unread: Int = 0) throws -> ChatChannel {
        try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: ["channel_id": id, "name": "Person \(id)", "type": "anonymous", "unread": unread, "encrypted": false, "is_joined": true] as [String: Any]))
    }
    private func sections(_ unread: Set<Int>) throws -> [ChatSidebarSection] {
        [.init(group: .starred, channels: try (1...10).map { try channel($0, unread: unread.contains($0) ? 1 : 0) }),
         .init(group: .conversations, channels: try (11...60).map { try channel($0, unread: unread.contains($0) ? 1 : 0) })]
    }
    func testHintsPointAtTheNearestHiddenBadge() throws {
        let rows = NativeSidebarUnread.rows(try sections([2, 5, 30, 50]), collapsed: [])
        XCTAssertEqual(rows.count, 62)
        // Rows 0 and 11 are the headers, so conversation 5 is row 5 and conversation 30 is row 31.
        XCTAssertEqual(NativeSidebarUnread.hints(rows, visible: 10..<20), .init(above: 5, below: 31))
        XCTAssertEqual(NativeSidebarUnread.hints(rows, visible: 0..<62), .init())
        XCTAssertEqual(NativeSidebarUnread.hints(rows, visible: 40..<90), .init(), "A stale range shows nothing")
        let closed = NativeSidebarUnread.rows(try sections([30, 50]), collapsed: [.conversations])
        XCTAssertEqual(closed.last, .header(.conversations, firstUnread: 30, lastUnread: 50, collapsed: true))
        XCTAssertEqual(NativeSidebarUnread.hints(closed, visible: 0..<8), .init(above: nil, below: 11))
        XCTAssertEqual(NativeSidebarUnread.hints(NativeSidebarUnread.rows(try sections([]), collapsed: [.conversations]), visible: 0..<8), .init())
    }

    func testMainWindowShowsTheHint() async throws {
        let model = try await NativeTimelineChecks.makeModel(); defer { model.signOutLocally() }
        model.channels += try (200...240).map { try channel($0, unread: $0 == 235 ? 2 : 0) }
        _ = try await renderEvidence(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), name: "sidebar-hint", width: 1000, height: 700)
    }

    @MainActor private final class Sidebar: ObservableObject { @Published var collapsed: Set<ChatSidebarGroup> = []; var unread: [ChatSidebarSection] = [] }
    private struct Harness: View {
        @ObservedObject var state: Sidebar
        let scroller: NativeSidebarScroller
        var body: some View {
            List {
                ForEach(state.unread) { section in
                    Section {
                        if !state.collapsed.contains(section.group) { ForEach(section.channels) { Text($0.name ?? "").padding(.vertical, 6) } }
                    } header: { Text(section.group.rawValue) }
                }
            }.listStyle(.plain)
                .overlay(NativeSidebarUnreadHints(rows: NativeSidebarUnread.rows(state.unread, collapsed: state.collapsed), scroller: scroller) { state.collapsed.remove($0) })
        }
    }
    func testRealListReportsHiddenBadgesAndScrollsToThem() async throws {
        let state = Sidebar(), scroller = NativeSidebarScroller(); state.unread = try sections([3, 50])
        let host = NSHostingView(rootView: Harness(state: state, scroller: scroller))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 300), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle(_ message: String, _ done: () -> Bool) async throws {
            for _ in 0..<150 where !done() { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertTrue(done(), message)
        }
        func shows(_ row: Int) -> Bool { scroller.table.map { table in table.enclosingScrollView!.documentVisibleRect.contains(table.rect(ofRow: row)) } ?? false }
        try await settle("One table row for each header and conversation") { scroller.table?.numberOfRows == 62 && scroller.hints == .init(above: nil, below: 51) }
        scroller.reveal(above: false) { _ in XCTFail("Nothing is collapsed") }
        try await settle("Scrolls to the badge below") { shows(51) && scroller.hints == .init(above: 3, below: nil) }
        scroller.reveal(above: true) { _ in XCTFail("Nothing is collapsed") }
        try await settle("Scrolls back to the badge above") { shows(3) && scroller.hints == .init(above: nil, below: 51) }
        // A closed group keeps its hint on the header, and following it opens the group.
        state.unread = try sections([40]); state.collapsed = [.conversations]
        try await settle("The table follows the closed group") { scroller.table?.numberOfRows == 12 && scroller.hints.below == 11 }
        scroller.reveal(above: false) { state.collapsed.remove($0) }
        try await settle("Opens the group and shows its first badge") { scroller.table?.numberOfRows == 62 && shows(41) && scroller.hints == .init() }
    }
}
