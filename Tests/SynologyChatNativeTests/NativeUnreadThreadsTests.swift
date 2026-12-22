import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// The open conversation says which of its threads has unread replies.
@MainActor final class NativeUnreadThreadsTests: XCTestCase {
    private let server = SessionTestServer()

    private func open() async throws -> NativeChatPreviewModel {
        server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
                           SessionTestServer.channel(23, more: ["name": "design-review", "unread_thread": ["2": 3, "9": 1], "subscribes": [2, 9]]),
                           SessionTestServer.channel(24, more: ["unread_thread": ["40": 2], "subscribes": [40]])]
        server.posts[23] = [SessionTestServer.post(1, in: 23, replies: 4), SessionTestServer.post(2, in: 23, replies: 4), SessionTestServer.post(3, in: 23)]
        server.answers["SYNO.Chat.Post.list"] = { fields in fields["thread_id"] == nil ? nil : ["posts": [Any]()] }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func buttons(_ host: NSView) -> [NativeReplyCountButton.Button] {
        ((host as? NativeReplyCountButton.Button).map { [$0] } ?? []) + host.subviews.flatMap(buttons)
    }

    func testReplyCountMarksOnlyTheThreadWithUnreadRepliesAndClears() async throws {
        let model = try await open()
        XCTAssertEqual(model.posts.map(model.unreadReplyCount), [0, 3, 0])
        XCTAssertEqual(model.openConversationUnreadReplies, 4)
        for native in [false, true] {
            model.channels[model.channels.firstIndex { $0.id == 23 }!].unread_thread = ["2": 3, "9": 1]
            var view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            if native { view = view.usingNativeMessageViewport() }
            for (size, width) in [("wide", 1180.0), ("compact", 820.0)] {
                _ = try await renderEvidence(view, name: "unread-threads-\(size)-\(native ? "native" : "standard")", width: width, height: 560)
            }
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1180, height: 700), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.contentView = nil; window.close() }
            func settle() async throws { for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) } }
            try await settle()
            XCTAssertEqual(Set(buttons(host).map(\.title)), ["4 replies", "4 replies · 3 unread"])
            let marked = try XCTUnwrap(buttons(host).first { $0.title.hasSuffix("unread") })
            XCTAssertEqual(marked.accessibilityLabel(), "Open thread with 4 replies")
            XCTAssertEqual(marked.accessibilityValue() as? String, "3 unread")

            // Reading the thread updates the same counts.
            model.channels[model.channels.firstIndex { $0.id == 23 }!].unread_thread = [:]
            try await settle()
            XCTAssertEqual(Set(buttons(host).map(\.title)), ["4 replies"])
            XCTAssertEqual(model.openConversationUnreadReplies, 0)
        }
    }

    func testThreadsOpenForOneConversationOrForAllOfThem() async throws {
        let model = try await open()
        for (channel, expected) in [(23, ["23"]), (0, ["23", "24", "5"])] as [(Int64, [String])] {
            var asked: Set<String> = []
            server.answers["SYNO.Chat.Post.thread_list"] = { fields in
                asked.insert(fields["channel_id"] ?? "")
                let rows = fields["channel_id"] == "23" ? [SessionTestServer.post(2, in: 23, replies: 4)] : []
                return ["search_results": rows, "related_posts": [Any](), "total": rows.count]
            }
            _ = try await renderEvidence(NativeThreadsView(model: model, channelID: channel), name: "threads-\(channel)", width: 740, height: 680)
            XCTAssertEqual(asked.sorted(), expected)
        }
    }
}
