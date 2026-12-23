import SwiftUI
import XCTest
@testable import SynologyChatNative

/// The pictures on the project's front page, with made-up people. Set NATIVE_EVIDENCE to keep them.
@MainActor final class NativeFrontPagePictureTests: XCTestCase {
#if DEBUG
    private func model() async throws -> NativeChatPreviewModel {
        func person(_ id: Int, _ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
            ["user_id": id, "username": name.lowercased(), "nickname": name, "type": "human", "human_type": "dsm", "status": "online"].merging(more) { _, new in new }
        }
        func message(_ id: Int, _ creator: Int, _ text: String, _ more: [String: Any] = [:]) -> [String: Any] {
            SessionTestServer.post(id, in: 23).merging(["creator_id": creator, "message": text, "create_at": 1_798_020_000_000 + id * 240_000, "update_at": 0]) { _, new in new }.merging(more) { _, new in new }
        }
        func like(_ name: String, _ people: [Int]) -> [String: Any] { ["sticker_name": name, "user_ids": people] }
        let server = SessionTestServer()
        server.users = [person(1, "Synobot", ["type": "bot", "bot_type": "synobot"]), person(10, "Sam", ["username": "synthetic"]), person(11, "Ann"), person(12, "Ben"),
                        person(13, "Cara", ["status": "offline"]), person(14, "Build", ["type": "bot", "bot_type": "chatbot", "has_url": true])]
        server.channels = [
            SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
            SessionTestServer.channel(22, more: ["name": "announcements"]),
            SessionTestServer.channel(23, more: ["name": "design-review", "purpose": "Weekly design review", "creator_id": 10]),
            SessionTestServer.channel(24, type: "private", more: ["name": "release-planning", "unread": 2]),
            SessionTestServer.channel(31, type: "anonymous", more: ["name": ""]),
            SessionTestServer.channel(32, type: "anonymous", more: ["name": "", "unread": 1]),
            SessionTestServer.channel(33, type: "anonymous", more: ["name": ""]),
            SessionTestServer.channel(34, type: "chatbot", more: ["name": "", "creator_id": 14])
        ]
        server.members = [5: [10], 22: [10, 11, 12, 13], 23: [10, 11, 12, 13, 14], 24: [10, 11], 31: [10, 11], 32: [10, 12], 33: [10, 13], 34: [10, 14]]
        let root = message(1, 11, "Morning all. The new sidebar is ready to look at.", ["comment_count": 3, "reactions": [like("thumbsup", [10, 12]), like("tada", [13])]])
        server.posts[23] = [root, message(5, 12, "Looks good to me. *One question* about the spacing in `Header.swift`."),
                            message(6, 14, "Build 412 passed."), message(7, 13, "The notes from Monday are at https://example.com/notes"),
                            message(8, 10, "Thanks! I will bring it to the review this afternoon."), message(9, 11, "🎉")].reversed()
        server.answers["SYNO.Chat.Post.list"] = { fields in
            guard fields["thread_id"] == "1" else { return nil }
            return ["posts": [message(4, 11, "Done, have another look.", ["thread_id": 1]), message(3, 10, "Could the unread count be a little bolder?", ["thread_id": 1]),
                              message(2, 12, "Much easier to scan than the old one.", ["thread_id": 1]), root]]
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        try await server.wait("names") { [31, 32, 33].allSatisfy { id in model.channels.first { $0.id == id }.map { !model.title($0).hasPrefix("Conversation") } == true } }
        return model
    }

    func testFrontPagePictures() async throws {
        let model = try await model()
        func draw(_ name: String, width: CGFloat, height: CGFloat) async throws {
            for style in [ChatAppearanceStyle.light, .dark] {
                var view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
                view.fixtureStyle = style
                let image = try await renderEvidence(view, name: "\(name)-\(style == .dark ? "dark" : "light")", width: width, height: height)
                XCTAssertEqual(image.size.width, width)
            }
        }
        try await draw("window", width: 1180, height: 760)
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 1 }))
        XCTAssertEqual(model.replies.map(\.id), [2, 3, 4])
        try await draw("thread", width: 1120, height: 720)
        XCTAssertNil(model.error)
    }
#endif
}
