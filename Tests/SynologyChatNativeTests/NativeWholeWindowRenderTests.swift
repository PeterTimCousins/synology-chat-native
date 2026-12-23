import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Mounts the complete main window with made-up people. Set NATIVE_EVIDENCE to keep the images.
@MainActor final class NativeWholeWindowRenderTests: XCTestCase {
    private static func person(_ id: Int, _ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["user_id": id, "username": name.lowercased(), "nickname": name, "type": "human", "human_type": "dsm", "status": "online"]
            .merging(more) { _, new in new }
    }
    private static func message(_ id: Int, _ creator: Int, _ text: String, in channel: Int, _ more: [String: Any] = [:]) -> [String: Any] {
        ["post_id": id, "channel_id": channel, "creator_id": creator, "type": "normal", "message": text, "thread_id": 0,
         "comment_count": 0, "create_at": 1_798_000_000_000 + id * 60_000, "update_at": 0].merging(more) { _, new in new }
    }

    private func server() -> SessionTestServer {
        let server = SessionTestServer()
        server.users = [Self.person(1, "Synobot", ["type": "bot", "bot_type": "synobot"]), Self.person(10, "Sam", ["username": "synthetic"]), Self.person(11, "Ann"), Self.person(12, "Ben", ["status": "offline"]),
                        Self.person(13, "Cara", ["is_disabled": true, "status": "offline"]),
                        Self.person(14, "Build", ["type": "bot", "bot_type": "chatbot", "has_url": true]),
                        Self.person(15, "Quiet", ["type": "bot", "bot_type": "chatbot", "has_url": false])]
        server.channels = [
            SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
            SessionTestServer.channel(23, more: ["name": "design-review", "purpose": "Weekly design review", "create_at": 1_790_000_000_000, "unread": 3]),
            SessionTestServer.channel(24, type: "private", more: ["name": "release-planning"]),
            SessionTestServer.channel(31, type: "anonymous", more: ["name": ""]),
            SessionTestServer.channel(32, type: "anonymous", more: ["name": "", "unread": 1, "unread_mention": 1]),
            SessionTestServer.channel(33, type: "anonymous", more: ["name": ""]),
            SessionTestServer.channel(34, type: "chatbot", more: ["name": "", "creator_id": 14]),
            SessionTestServer.channel(35, type: "chatbot", more: ["name": "", "creator_id": 15])
        ]
        server.members = [5: [10], 23: [10, 11, 12, 13, 14], 24: [10, 11], 31: [10, 11], 32: [10, 12], 33: [10, 13], 34: [10, 14], 35: [10, 15]]
        server.posts[23] = [
            Self.message(1, 11, "Morning all. The new sidebar is ready to look at.", in: 23),
            Self.message(2, 12, "Looks good to me. *One question* about the spacing in `Header.swift`.", in: 23),
            Self.message(3, 14, "Build 412 passed.", in: 23), Self.message(4, 13, "I left some notes before I finished up.", in: 23),
            Self.message(5, 11, "@u:10 can you check the last one?", in: 23, ["comment_count": 2, "reactions": [["sticker_name": "thumbsup", "user_ids": [10, 12]]]]),
            Self.message(6, 10, "Yes, on it now.", in: 23), Self.message(7, 10, "The plan is at https://example.com/plan", in: 23)
        ].reversed()
        server.posts[33] = [Self.message(1, 13, "Thanks for everything!", in: 33)]
        server.posts[5] = [Self.message(1, 1, "", in: 5, ["type": "system", "system_props": ["event": "welcome.message", "trigger_user_id": 10]]),
                           Self.message(2, 1, "", in: 5, ["type": "system", "system_props": ["event": "channel.close", "trigger_user_id": 11,
                                "extra": ["channel": ["channel_id": 40, "name": "old-project", "type": "private"], "reason": "user_trigger"]]]),
                           Self.message(3, 1, "", in: 5, ["type": "system", "system_props": ["event": "encrypt.notify", "trigger_user_id": 11]])].reversed()
        return server
    }

    func testMainWindowWithEachKindOfConversation() async throws {
        let server = server()
        let model = server.model()
        defer { model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        for (id, name) in [(23, "channel"), (33, "deactivated-person"), (31, "empty-direct"), (35, "bot-without-url"), (5, "my-space")] as [(Int64, String)] {
            model.selection = id
            model.loadSelection()
            await model.historyTask?.value
            for size in [CGSize(width: 1180, height: 760), CGSize(width: 820, height: 560)] {
                let image = try await renderEvidence(NativeChatPreviewView(model: model), name: "window-\(name)-\(Int(size.width))",
                                                     width: size.width, height: size.height)
                XCTAssertEqual(image.size.width, size.width, "\(name) does not fit \(Int(size.width)) points")
            }
            XCTAssertNil(model.error, name)
        }
    }

#if DEBUG
    func testMainWindowInTheLightThemeKeepsItsDarkSidebar() async throws {
        let server = server(), model = server.model()
        defer { model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23
        model.loadSelection()
        await model.historyTask?.value
        for scheme in [ColorScheme.light, .dark] {
            var view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            view.fixtureStyle = scheme == .light ? .light : .dark
            let image = try await renderEvidence(view, name: "window-theme-\(scheme)", width: 1180, height: 760)
            func brightness(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
                let scale = CGFloat(image.pixelsWide) / 1180
                return try XCTUnwrap(image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)).brightnessComponent
            }
            XCTAssertLessThan(try brightness(120, 640), 0.15, "The sidebar is dark in the \(scheme) theme")
            if scheme == .light { XCTAssertGreaterThan(try brightness(900, 620), 0.95) } else { XCTAssertLessThan(try brightness(900, 620), 0.2) }
        }
    }
#endif

    func testDeactivatedPeopleAreListedInNewConversationAndTheirHistoryOpens() async throws {
        let server = server(), model = server.model()
        defer { model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        let snapshot = try await model.loadQuickSwitcher()
        let listed = snapshot.deactivatedConversations()
        XCTAssertEqual(listed.map { $0.channel?.id }, [33])
        XCTAssertEqual(snapshot.deactivatedConversations(query: "car").count, 1)
        XCTAssertTrue(snapshot.deactivatedConversations(query: "ann").isEmpty, "Active people stay in the ordinary list")
        for deactivated in [false, true] {
            _ = try await renderEvidence(NativeNewConversationView.renderFixture(model: model, snapshot: snapshot, selected: [], encrypted: false, showsDeactivated: deactivated),
                                         name: "new-conversation-\(deactivated ? "deactivated" : "people")", width: 540, height: 680)
        }
        let opened = try await model.openQuickSwitch(try XCTUnwrap(listed.first), snapshot: snapshot)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.selection, 33)
        XCTAssertFalse(model.selectedConversationIsWritable)
    }
}
