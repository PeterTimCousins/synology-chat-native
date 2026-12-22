import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Typing must not get slower because an account has many conversations and people.
@MainActor final class NativeTypingCostTests: XCTestCase {
    private func largeAccount() async throws -> NativeChatPreviewModel {
        let server = SessionTestServer()
        server.users = [SessionTestServer.me] + (100..<3100).map {
            ["user_id": $0, "username": "person\($0)", "nickname": "Person \($0)", "type": "human", "human_type": "dsm", "status": "online"]
        }
        server.channels = [SessionTestServer.channel(23)]
        for index in 0..<300 {
            let id = 1000 + index, members = index % 5 == 0 ? [10, 100 + index * 10, 101 + index * 10, 102 + index * 10] : [10, 100 + index * 10]
            server.channels.append(SessionTestServer.channel(id, type: "anonymous", more: ["name": "", "total_member_count": members.count, "channel_order_time": id]))
            server.members[id] = members
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        XCTAssertTrue(model.connected, model.error ?? "")
        try await server.wait("every name") { model.channels.allSatisfy { $0.type != "anonymous" || model.channelMemberIDs[$0.id] != nil } }
        model.selection = 23
        try await server.settle()
        return model
    }

    private func milliseconds(_ count: Int, _ work: (Int) -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        for index in 0..<count { work(index) }
        return (CFAbsoluteTimeGetCurrent() - start) * 1000 / Double(count)
    }

    func testTypingWithThreeHundredConversationsAndThreeThousandPeople() async throws {
        let model = try await largeAccount()
        // What the sidebar asks the model for while one character is typed.
        let sidebar = milliseconds(20) { index in
            model.draft = String(repeating: "a", count: index + 1)
            for channel in model.sidebarSections(query: "").flatMap(\.channels).prefix(24) {
                _ = model.title(channel); _ = model.title(channel); _ = model.sidebarUser(channel)
                _ = model.directPresence(channel); _ = model.deactivatedPeer(channel); _ = model.sidebarLabel(channel)
            }
        }
        let rebuilt = milliseconds(5) { _ in model.names = model.names; _ = model.sidebarSections(query: "") }
        XCTAssertLessThan(sidebar, rebuilt / 2, "Typing must not build and sort the sidebar again")
        // The whole window, laid out after each character.
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1100, height: 720), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        var total = 0.0
        for index in 0..<20 {
            let start = CFAbsoluteTimeGetCurrent()
            model.draft = String(repeating: "b", count: index + 1)
            await Task.yield(); host.layoutSubtreeIfNeeded()
            total += (CFAbsoluteTimeGetCurrent() - start) * 1000
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        print(String(format: "TYPING COST sidebar %.2f ms, window %.2f ms per character", sidebar, total / 20))
    }

    func testKeptTitlesAndSidebarFollowEveryChange() async throws {
        let server = SessionTestServer()
        server.users.append(["user_id": 6, "username": "ann.b", "nickname": "Ann", "type": "human", "human_type": "dsm"])
        server.users.append(["user_id": 7, "username": "bob", "nickname": "Bob", "type": "human", "human_type": "dsm"])
        server.channels = [SessionTestServer.channel(23)] + [93, 94].map { SessionTestServer.channel($0, type: "anonymous", more: ["name": "", "members": [10, $0 == 93 ? 6 : 7], "total_member_count": 2, "channel_order_time": 5]) }
        server.members = [93: [10, 6], 94: [10, 7]]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        try await server.settle()
        func rows(_ query: String = "") -> [String] { model.sidebarSections(query: query).filter { $0.group == .conversations }.flatMap(\.channels).map(model.title) }
        XCTAssertEqual(rows(), ["Ann", "Bob"])
        XCTAssertEqual(rows("bob"), ["Bob"]); XCTAssertEqual(rows("ann.b"), ["Ann"]); XCTAssertEqual(rows(), ["Ann", "Bob"])
        // A renamed person moves the conversation.
        server.users[1]["nickname"] = "Zoe"
        try await model.refreshUserProfiles()
        XCTAssertEqual(rows(), ["Bob", "Zoe"])
        XCTAssertEqual(model.directoryUser(6)?.nickname, "Zoe")
        XCTAssertEqual(model.sidebarUser(try XCTUnwrap(model.channels.first { $0.id == 93 }))?.nickname, "Zoe")
        // A star moves it to another section.
        server.channels[2]["is_star"] = true
        try await model.refreshConversationOrganization()
        XCTAssertEqual(rows(), ["Zoe"])
        model.signOutLocally()
        XCTAssertEqual(rows(), [])
        XCTAssertNil(model.directoryUser(6))
    }
}
