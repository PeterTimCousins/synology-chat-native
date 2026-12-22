import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Threads, saved and pinned messages, files and search results load further pages while scrolling.
@MainActor final class NativeListEndObserverTests: XCTestCase {
    private final class List: ObservableObject {
        @Published var count = 30
        @Published var canLoad = true
        var loads = 0
    }
    private struct ListView: View {
        @ObservedObject var list: List
        var body: some View {
            ScrollView {
                LazyVStack(spacing: 0) { ForEach(0..<list.count, id: \.self) { Text("Row \($0)").frame(height: 40) } }
                    .background(NativeListEndObserver(canLoad: list.canLoad) { list.loads += 1 })
            }
        }
    }
    @MainActor private struct Mounted {
        let host: NSView, window: NSWindow
        var scroll: NSScrollView {
            get throws {
                func find(_ view: NSView) -> NSView? { view is NativeListEndObserver.Observer ? view : view.subviews.lazy.compactMap(find).first }
                return try XCTUnwrap(find(host)?.enclosingScrollView)
            }
        }
        func views<T: NSView>(_ type: T.Type, in parent: NSView? = nil) -> [T] {
            let parent = parent ?? host
            return ((parent as? T).map { [$0] } ?? []) + parent.subviews.flatMap { views(type, in: $0) }
        }
        /// A scrolled list answers a hit test, but does not list its rows as children.
        func button(_ label: String) -> AnyObject? {
            for y in stride(from: 5, to: Int(host.bounds.height), by: 8) {
                for x in stride(from: 5, to: Int(host.bounds.width), by: 12) {
                    let point = window.convertPoint(toScreen: host.convert(NSPoint(x: x, y: y), to: nil))
                    guard let hit = host.accessibilityHitTest(point) as AnyObject?, hit.accessibilityRole?() == .button else { continue }
                    if [hit.accessibilityLabel?(), hit.accessibilityTitle?()].contains(label) { return hit }
                }
            }
            return nil
        }
        func settle(_ turns: Int = 6) async throws {
            for _ in 0..<turns { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        }
        func move(toEnd distance: CGFloat) throws {
            let scroll = try scroll
            let y = max(0, scroll.documentView!.bounds.maxY - scroll.documentVisibleRect.height - distance)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
        }
        func post(_ name: Notification.Name) throws { NotificationCenter.default.post(name: name, object: try scroll) }
        func gesture(toEnd distances: CGFloat...) async throws {
            try post(NSScrollView.willStartLiveScrollNotification)
            for distance in distances { try move(toEnd: distance); try post(NSScrollView.didLiveScrollNotification); try await settle(3) }
            try post(NSScrollView.didEndLiveScrollNotification)
            try await settle()
        }
    }
    private func mount<V: View>(_ view: V, width: CGFloat = 400, height: CGFloat = 400) async throws -> Mounted {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        addTeardownBlock { @MainActor in window.contentView = nil; window.close() }
        let mounted = Mounted(host: host, window: window)
        try await mounted.settle(20)
        return mounted
    }

    func testEachGestureTowardTheEndLoadsOnce() async throws {
        let list = List(), view = try await mount(ListView(list: list))
        XCTAssertEqual(list.loads, 0)
        try await view.gesture(toEnd: 700, 400, 250)
        XCTAssertEqual(list.loads, 0, "Too early")
        try await view.gesture(toEnd: 180, 100, 0, 60, 0)
        XCTAssertEqual(list.loads, 1)
        list.count = 60; try await view.settle()
        XCTAssertEqual(list.loads, 1, "New rows are not a scroll")
        try await view.gesture(toEnd: 100)
        XCTAssertEqual(list.loads, 2)
        list.count = 90; try await view.settle()
        try view.move(toEnd: 300); try await view.settle()
        // A wheel without gesture phases sends single steps.
        try view.post(NSScrollView.didLiveScrollNotification)
        try view.move(toEnd: 150); try view.post(NSScrollView.didLiveScrollNotification); try await view.settle()
        XCTAssertEqual(list.loads, 3)
    }

    func testOtherMovementsAndUnavailablePagesDoNotLoad() async throws {
        let list = List(), view = try await mount(ListView(list: list))
        try view.move(toEnd: 0); try await view.settle()
        XCTAssertEqual(list.loads, 0, "Restoring a position is not a scroll")
        try await view.gesture(toEnd: 60, 120, 190)
        XCTAssertEqual(list.loads, 0, "Scrolling away from the end")
        list.canLoad = false; try await view.settle()
        for _ in 0..<3 { try await view.gesture(toEnd: 300, 0) }
        XCTAssertEqual(list.loads, 0, "Loading, or the last page failed")
        list.canLoad = true; list.count = 3; try await view.settle()
        for _ in 0..<3 { try await view.gesture(toEnd: 0) }
        XCTAssertEqual(list.loads, 0, "A list that fits keeps its button")
    }

    private func row(_ id: Int) -> [String: Any] {
        SessionTestServer.post(id, in: 23, replies: 2).merging([
            "type": "file", "message": "Message \(id)", "star_at": 1_798_000_000_000 - id, "last_pin_at": 1_798_000_000_000 - id, "is_star": true,
            "create_at": 1_798_000_000_000 - id * 60_000, "file_props": ["name": "File \(id).txt", "size": 100, "type": "file"]
        ]) { _, new in new }
    }

    func testEveryListLoadsFurtherAndLeavesAFailedPageToThePersonReading() async throws {
        for name in ["threads", "saved", "pinned", "files", "search"] {
            let server = SessionTestServer()
            server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]), SessionTestServer.channel(23, more: ["subscribes": Array(1...75)])]
            var offsets: [Int] = [], failing = false
            let pages: ([String: String]) -> [String: Any]? = { fields in
                guard fields["limit"] != "1" else { return nil }
                let offset = Int(fields["offset"] ?? "") ?? 0
                offsets.append(offset)
                if failing { return ["unexpected": true] }
                return ["search_results": Array((1...75).map(self.row).dropFirst(offset).prefix(25)), "related_posts": [Any](), "total": 75]
            }
            server.answers["SYNO.Chat.Post.search"] = pages; server.answers["SYNO.Chat.Post.thread_list"] = pages
            let model = server.model()
            addTeardownBlock { @MainActor in model.signOutLocally() }
            await server.connect(model)
            try await server.wait("live") { model.liveStatus == .live }
            model.selection = 23; model.loadSelection(); await model.historyTask?.value
            let content: AnyView
            switch name {
            case "threads": content = AnyView(NativeThreadsView(model: model, channelID: 23))
            case "saved": content = AnyView(NativeMessageCollection(model: model))
            case "pinned": content = AnyView(NativeMessageCollection(model: model, channelID: 23))
            case "files": content = AnyView(NativeConversationLibrary(model: model, channelID: 23, close: {}))
            default: content = AnyView(NativeMessageSearchView(model: model, hashtag: "tag", fixedChannelID: 23))
            }
            offsets = []
            let view = try await mount(content, width: 740, height: 680)
            try await server.wait(name + " first page") { !offsets.isEmpty }
            try await view.settle(30)
            XCTAssertEqual(offsets, [0], name)
            let height = try view.scroll.documentView!.bounds.height
            XCTAssertGreaterThan(height, 1200, name)
            try await view.gesture(toEnd: 500, 100, 0)
            try await server.wait(name + " next page") { offsets.count == 2 }
            try await view.settle(30)
            XCTAssertEqual(offsets, [0, 25], name)
            XCTAssertGreaterThan(try view.scroll.documentView!.bounds.height, height + 500, name)
            failing = true
            for _ in 0..<3 { try await view.gesture(toEnd: 500, 100, 0); try await view.settle(20) }
            XCTAssertEqual(offsets, [0, 25, 50], name + " repeated a failed page")
        }
    }

    private var offsets: [String] = []
    /// Threads in a busy conversation are a minute apart, and in a quiet one a day apart.
    private func threads(busy: Int, quiet: Int) async throws -> (SessionTestServer, Mounted) {
        let server = SessionTestServer(), base = 1_798_000_000_000
        func rows(_ ids: [Int], in channel: Int, every gap: Int) -> [[String: Any]] {
            ids.enumerated().map { index, id in
                SessionTestServer.post(id, in: channel, replies: 2).merging(["create_at": base - (index + 1) * gap, "update_at": base - (index + 1) * gap]) { _, new in new }
            }
        }
        let first = Array(1...busy), second = Array(101...100 + quiet)
        let all = [23: rows(first, in: 23, every: 60_000), 24: rows(second, in: 24, every: 86_400_000)]
        server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
                           SessionTestServer.channel(23, more: ["subscribes": first]), SessionTestServer.channel(24, more: ["subscribes": second])]
        offsets = []
        server.answers["SYNO.Chat.Post.thread_list"] = { [unowned self] fields in
            offsets.append("\(fields["channel_id"] ?? ""):\(fields["offset"] ?? "")")
            let rows = all[Int(fields["channel_id"] ?? "") ?? 0] ?? []
            return ["search_results": Array(rows.dropFirst(Int(fields["offset"] ?? "") ?? 0).prefix(25)), "related_posts": [Any](), "total": rows.count]
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        let view = try await mount(NativeThreadsView(model: model).environment(\.accessibilityEnabled, true), width: 740, height: 680)
        try await server.wait("threads") { offsets.count == 3 }
        try await view.settle(30)
        XCTAssertEqual(offsets.sorted(), ["23:0", "24:0", "5:0"]); offsets = []
        return (server, view)
    }

    func testThreadsLoadFurtherOnlyWhereNewOnesFollowTheOnesBeingRead() async throws {
        do {
            // The next busy page belongs above the quiet conversation's older threads at the end.
            let (server, view) = try await threads(busy: 75, quiet: 20)
            try await view.gesture(toEnd: 500, 190, 100)
            try await view.settle(30)
            XCTAssertEqual(offsets, [])
            try await view.gesture(toEnd: 0)
            XCTAssertEqual(try XCTUnwrap(view.button("Load more threads")).accessibilityPerformPress?(), true)
            try await server.wait("button") { offsets == ["23:25"] }
        }
        do {
            let (server, view) = try await threads(busy: 20, quiet: 60)
            try await view.gesture(toEnd: 500, 190, 100)
            try await server.wait("next page") { offsets == ["24:25"] }
        }
    }

    func testLoadingWhileScrollingKeepsAFailedActionInView() async throws {
        for name in ["threads", "saved", "pinned"] {
            let server = SessionTestServer()
            server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]), SessionTestServer.channel(23, more: ["subscribes": Array(1...75)])]
            var offsets: [Int] = []
            let pages: ([String: String]) -> [String: Any]? = { fields in
                guard fields["limit"] != "1" else { return nil }
                let offset = Int(fields["offset"] ?? "") ?? 0
                offsets.append(offset)
                return ["search_results": Array((1...75).map(self.row).dropFirst(offset).prefix(25)), "related_posts": [Any](), "total": 75]
            }
            server.answers["SYNO.Chat.Post.search"] = pages; server.answers["SYNO.Chat.Post.thread_list"] = pages
            let model = server.model()
            addTeardownBlock { @MainActor in model.signOutLocally() }
            await server.connect(model)
            try await server.wait("live") { model.liveStatus == .live }
            model.selection = 23; model.loadSelection(); await model.historyTask?.value
            offsets = []
            let content = name == "threads" ? AnyView(NativeThreadsView(model: model, channelID: 23))
                : AnyView(NativeMessageCollection(model: model, channelID: name == "pinned" ? 23 : nil))
            let view = try await mount(content.environment(\.accessibilityEnabled, true), width: 740, height: 680)
            try await server.wait(name + " first page") { offsets == [0] }
            try await view.settle(30)
            let height = try view.scroll.frame.height
            // The server refuses, and the reason takes some of the list's height.
            let action = name == "threads" ? "Unfollow" : "Remove from saved"
            XCTAssertEqual(try XCTUnwrap(view.button(action), name).accessibilityPerformPress?(), true, name)
            try await server.wait(name + " failure") { view.host.layoutSubtreeIfNeeded(); return ((try? view.scroll.frame.height) ?? height) < height - 20 }
            let reported = try view.scroll.frame.height
            try await view.settle(10)
            try await view.gesture(toEnd: 500, 100)
            try await server.wait(name + " next page") { offsets == [0, 25] }
            try await view.settle(20)
            XCTAssertEqual(try view.scroll.frame.height, reported, accuracy: 1, name + " forgot the failed action")
            try await view.gesture(toEnd: 0)
            let more = name == "threads" ? "Load more threads" : "Load more \(name) messages"
            try await server.wait(name + " last page") { offsets.count == 3 || view.button(more)?.accessibilityPerformPress?() == true }
        }
    }
}
