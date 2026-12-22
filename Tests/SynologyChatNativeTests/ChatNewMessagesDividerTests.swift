#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

final class ChatNewMessagesDividerTests: XCTestCase {
    private typealias Message = ChatNewMessagesDivider.Message
    private func page(_ times: [Double], own: Set<Double> = []) -> [Message] {
        times.map { Message(id: Int64($0), time: $0, isOwn: own.contains($0)) }
    }

    func testOpeningMarksTheFirstUnreadMessageFromSomeoneElse() {
        var divider = ChatNewMessagesDivider(lastViewed: 20)
        divider.update(page([10, 20, 30, 40]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 30)
        divider = .init(lastViewed: 20)
        divider.update(page([10, 20, 30, 40], own: [30]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 40)
        divider = .init(lastViewed: 40)
        divider.update(page([10, 20, 30, 40]), hasEarlier: false, reading: false)
        XCTAssertNil(divider.postID)
    }

    func testUnknownLastViewedTimeShowsNoDivider() {
        for value in [nil, 0, -1, Double.nan, .infinity] as [Double?] {
            var divider = ChatNewMessagesDivider(lastViewed: value)
            divider.update(page([10, 20]), hasEarlier: false, reading: false)
            XCTAssertNil(divider.postID)
        }
    }

    func testPartialPageWaitsForTheBoundaryToLoad() {
        var divider = ChatNewMessagesDivider(lastViewed: 20)
        divider.update(page([30, 40]), hasEarlier: true, reading: false)
        XCTAssertNil(divider.postID)
        divider.update(page([10, 20, 25, 30, 40]), hasEarlier: true, reading: false)
        XCTAssertEqual(divider.postID, 25)
        divider = .init(lastViewed: 20)
        divider.update(page([30, 40]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 30)
    }

    func testReadingKeepsAnExistingDividerAndNeverStartsOne() {
        var divider = ChatNewMessagesDivider(lastViewed: 20)
        divider.update(page([10, 20, 30]), hasEarlier: false, reading: false)
        divider.update(page([10, 20, 30]), hasEarlier: false, reading: true)
        divider.update(page([10, 20, 30, 40]), hasEarlier: false, reading: true)
        XCTAssertEqual(divider.postID, 30)
        // Scrolling back to find it does not remove it.
        divider.update(page([10, 20, 30, 40]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 30)

        divider = .init(lastViewed: 20)
        divider.update(page([10, 20]), hasEarlier: false, reading: true)
        divider.update(page([10, 20, 30]), hasEarlier: false, reading: true)
        XCTAssertNil(divider.postID)
    }

    func testArrivalWhileAwayMovesTheDividerOnceAndIgnoresOwnMessages() {
        var divider = ChatNewMessagesDivider(lastViewed: 20)
        divider.update(page([10, 20, 30]), hasEarlier: false, reading: false)
        divider.update(page([10, 20, 30]), hasEarlier: false, reading: true)
        divider.update(page([10, 20, 30, 40], own: [40]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 30)
        divider.update(page([10, 20, 30, 40, 50], own: [40]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 50)
        divider.update(page([10, 20, 30, 40, 50, 60], own: [40]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 50)
        divider.update(page([10, 20, 30, 40, 60], own: [40]), hasEarlier: false, reading: false)
        XCTAssertEqual(divider.postID, 60, "A deleted message hands the divider to the next unread one")
    }

    @MainActor private func post(_ id: Int64, creator: Int64 = 6, at time: Double) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self, from: Data(
            #"{"post_id":\#(id),"channel_id":23,"creator_id":\#(creator),"message":"Message \#(id)","type":"normal","create_at":\#(Int64(time))}"#.utf8))
    }

    @MainActor func testModelFollowsReadingWindowAndConversationChanges() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions: false)
        defer { model.signOutLocally() }
        let me: Int64 = 10 // the fixture's signed-in account
        let day = 1_894_701_600_000.0
        func channel(_ id: Int64, viewed: Double) throws -> ChatChannel {
            try JSONDecoder().decode(ChatChannel.self, from: Data(
                #"{"channel_id":\#(id),"name":"Synthetic \#(id)","type":"private","encrypted":false,"unread":2,"is_joined":true,"last_view_at":\#(Int64(viewed))}"#.utf8))
        }
        model.selection = nil
        model.channels = [try channel(23, viewed: day), try channel(24, viewed: day)]
        model.selection = 23
        model.posts = [try post(1, at: day), try post(2, at: day + 1000), try post(3, at: day + 2000)]
        XCTAssertEqual(model.newMessagesPostID, 2)
        model.updateReadingVisibility(active: true, atBottom: true)
        XCTAssertEqual(model.newMessagesPostID, 2)

        // The sidebar still reports the old last-viewed time when the reader returns.
        model.selection = 24
        XCTAssertNil(model.newMessagesPostID)
        model.selection = 23
        model.posts = [try post(1, at: day), try post(2, at: day + 1000), try post(3, at: day + 2000)]
        XCTAssertNil(model.newMessagesPostID)

        model.updateReadingVisibility(active: true, atBottom: true)
        model.updateReadingVisibility(active: false, atBottom: true)
        model.posts.append(try post(4, creator: me, at: day + 3000))
        XCTAssertNil(model.newMessagesPostID)
        model.posts.append(try post(5, at: day + 4000))
        XCTAssertEqual(model.newMessagesPostID, 5)
    }

    /// The server sends system messages from its own account and names the person who acted.
    @MainActor func testOwnChannelChangesAreNotNewMessages() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions: false)
        defer { model.signOutLocally() }
        let me: Int64 = 10, day = 1_894_701_600_000.0
        func change(_ id: Int64, by user: Int64, at time: Double) throws -> ChatPost {
            try JSONDecoder().decode(ChatPost.self, from: Data(
                #"{"post_id":\#(id),"channel_id":23,"creator_id":1,"message":"","type":"system","create_at":\#(Int64(time)),"system_props":{"event":"channel.purpose","effective_user_id":\#(user)}}"#.utf8))
        }
        let seen = try post(1, at: day), own = try change(2, by: me, at: day + 1000), other = try change(3, by: 6, at: day + 2000)
        model.selection = nil
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(
            #"{"channel_id":23,"name":"Synthetic 23","type":"private","encrypted":false,"unread":2,"is_joined":true,"last_view_at":\#(Int64(day))}"#.utf8))]
        model.selection = 23
        model.posts = [seen, own]
        XCTAssertNil(model.newMessagesPostID)
        XCTAssertEqual(model.newMessageCount, 0)
        model.posts = [seen, own, other]
        XCTAssertEqual(model.newMessagesPostID, 3)
        XCTAssertEqual(model.newMessageCount, 1)

        XCTAssertNil(ChatUnreadWindow(posts: [seen, own], viewedAt: day, userID: me, unread: nil))
        XCTAssertEqual(ChatUnreadWindow(posts: [seen, own, other], viewedAt: day, userID: me, unread: nil)?.firstUnreadID, 3)
    }

    /// Set NATIVE_NEW_MESSAGES_EVIDENCE to a folder to keep the rendered windows.
    @MainActor func testBothReadersDrawOneDividerWithTheDateWhenItChanges() async throws {
        for (name, native, newDay) in [("standard", false, false), ("native", true, false), ("standard-new-day", false, true)] {
            let model = try await NativeTimelineChecks.makeModel(actions: false)
            defer { model.signOutLocally() }
            for _ in 0..<100 where model.posts.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
            let selected = try XCTUnwrap(model.selection)
            let index = try XCTUnwrap(model.channels.firstIndex { $0.id == selected })
            let start = 1_894_701_600_000.0, gap = newDay ? 86_400_000.0 : 60_000
            let fields: [String: Any] = ["channel_id": selected, "name": "Synthetic", "type": "private", "encrypted": false,
                                         "unread": 2, "is_joined": true, "last_view_at": start]
            let base = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            let view = native ? base.usingNativeVirtualTimeline() : base
            let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            func settle() async throws { for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) } }
            try await settle()
            model.selection = nil; try await settle()
            model.channels[index] = try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: fields))
            model.selection = selected; try await settle()
            func message(_ id: Int64, _ time: Double) throws -> ChatPost {
                try JSONDecoder().decode(ChatPost.self, from: Data(
                    #"{"post_id":\#(id),"channel_id":\#(selected),"creator_id":6,"message":"Message \#(id)","type":"normal","create_at":\#(Int64(time))}"#.utf8))
            }
            model.canLoadOlder = false
            model.posts = [try message(1, start - 1000), try message(2, start), try message(3, start + gap), try message(4, start + gap + 1000)]
            try await settle()
            XCTAssertEqual(model.newMessagesPostID, 3, name)
            var labels: [String] = [], pending: [AnyObject] = [host], visited = Set<ObjectIdentifier>()
            while let element = pending.popLast() {
                guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
                if element.accessibilityRole?() == .staticText, let label = (element as? NSTextField)?.stringValue ?? element.accessibilityLabel?(),
                   label.hasSuffix("New messages") { labels.append(label) }
                pending += (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            XCTAssertEqual(Set(labels).count, 1, "\(name): \(labels)")
            XCTAssertEqual(labels.first?.contains(" · "), newDay, name)
            if let folder = ProcessInfo.processInfo.environment["NATIVE_NEW_MESSAGES_EVIDENCE"] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            }
        }
    }
}
#endif
