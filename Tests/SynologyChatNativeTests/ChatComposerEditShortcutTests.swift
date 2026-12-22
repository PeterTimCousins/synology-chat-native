#if DEBUG
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatComposerEditShortcutTests: XCTestCase {
    private func post(_ id: Int64, type: String = "normal", owner: Int64 = 10, date: Date = Date(),
                      root: Int64 = 0, deleted: Bool = false, snippet: Bool = false) throws -> ChatPost {
        var data: [String: Any] = ["post_id": id, "channel_id": 23, "creator_id": owner, "thread_id": root,
                                   "message": "Message", "type": type, "create_at": date.timeIntervalSince1970 * 1000]
        if deleted { data["delete_at"] = 1000 }
        if snippet { data["file_props"] = ["is_snippet": true, "name": "note.txt", "size": 4] }
        return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: data))
    }

    func testLastEligibleMessageUsesNASPolicyAndLoadedTimeline() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        model.draft = ""
        let old = try post(9001, date: Date().addingTimeInterval(-3600))
        let caption = try post(9002, type: "file")
        let snippet = try post(9003, type: "file", snippet: true)
        model.posts = [caption, old, snippet, try post(9004, owner: 20), try post(9005, type: "vote"),
                       try post(9006, type: "sticker"), try post(9007, deleted: true), try post(9008, type: "system")]
        func result() -> Int64? { model.lastEditablePost(channelID: 23, rootID: nil)?.id }
        func policy(_ enabled: Bool, minutes: Int64) {
            model.handleLiveEvent(.init(name: "client.setting.update", payload: .object([
                "allow_edit_message": .bool(enabled), "allow_edit_message_time_within_min": .integer(minutes)
            ])))
        }
        XCTAssertEqual(result(), snippet.id)
        model.posts.removeAll { $0.id == snippet.id }
        policy(true, minutes: 10)
        XCTAssertEqual(result(), caption.id)
        policy(true, minutes: -1)
        XCTAssertEqual(result(), old.id)
        policy(false, minutes: 0)
        XCTAssertNil(result())
        policy(true, minutes: 0)
        model.draft = " "
        XCTAssertNil(result())
        XCTAssertNil(model.lastEditablePost(channelID: 24, rootID: nil))
    }

    func testReplyShortcutExcludesParentAndCannotReopenAfterDraftOrThreadChanges() async throws {
        let model = try await NativeTimelineChecks.makeModel()
        defer { model.signOutLocally() }
        let root = try XCTUnwrap(model.posts.first { $0.id == 1003 })
        await model.openThread(root)
        model.replyDraft = ""
        let reply = try XCTUnwrap(model.lastEditablePost(channelID: 23, rootID: root.id))
        XCTAssertEqual(reply.id, 1102)
        model.replies += [root, try post(9080, root: 1004)]
        XCTAssertEqual(model.lastEditablePost(channelID: 23, rootID: root.id)?.id, reply.id)
        model.requestInlineComposerEdit(reply, rootID: root.id)
        let request = try XCTUnwrap(model.editRequest(inThread: true))
        XCTAssertFalse(model.claimComposerEdit(request, post: root, inThread: true))
        XCTAssertFalse(model.claimComposerEdit(request, post: reply, inThread: false))
        XCTAssertTrue(model.claimComposerEdit(request, post: reply, inThread: true))
        XCTAssertFalse(model.claimComposerEdit(request, post: reply, inThread: true))
        model.requestInlineComposerEdit(reply, rootID: root.id)
        let next = try XCTUnwrap(model.editRequest(inThread: true))
        model.replyDraft = "Local draft"
        model.replyDraft = ""
        XCTAssertFalse(model.claimComposerEdit(next, post: reply, inThread: true))
        model.requestInlineComposerEdit(reply, rootID: root.id)
        model.closeThread()
        XCTAssertNil(model.editRequest(inThread: true))
    }
}
#endif
