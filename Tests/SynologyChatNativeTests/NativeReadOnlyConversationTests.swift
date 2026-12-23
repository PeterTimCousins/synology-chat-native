import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeReadOnlyConversationTests: XCTestCase {
    private let server = SessionTestServer()

    private func person(_ id: Int, _ more: [String: Any] = [:]) -> [String: Any] {
        ["user_id": id, "username": "robin", "nickname": "Robin", "type": "human", "human_type": "dsm"].merging(more) { $1 }
    }
    private func connected(peer: [String: Any]?, channel: [String: Any], members: [Int]? = [10, 6]) async throws -> NativeChatPreviewModel {
        server.users = [SessionTestServer.me] + (peer.map { [$0] } ?? [])
        server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]), channel, SessionTestServer.channel(23)]
        if let members { server.members[31] = members }
        server.posts[31] = [SessionTestServer.post(100, in: 31), SessionTestServer.post(101, in: 31, replies: 1)]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        model.selection = 31; model.loadSelection()
        try await server.wait("live") { model.liveStatus == .live }
        await model.historyTask?.value
        try await server.wait("directory") { model.directoryIsCurrent }
        // The member lists come after the conversations, and sign-in does not wait for them.
        if channel["type"] as? String == "anonymous", members != nil { try await server.wait("members") { model.channelMemberIDs[31] != nil } }
        return model
    }
    private var direct: [String: Any] { SessionTestServer.channel(31, type: "anonymous") }
    private var bot: [String: Any] { SessionTestServer.channel(31, type: "chatbot", more: ["creator_id": 6]) }

    func testAnUnavailablePersonCannotBeWrittenToButEverythingElseStays() async throws {
        for change: [String: Any] in [["is_disabled": true], ["deleted": true]] {
            let model = try await connected(peer: person(6, change), channel: direct)
            let channel = try XCTUnwrap(model.selectedChannel), post = try XCTUnwrap(model.posts.first)
            XCTAssertEqual(model.readOnlyConversation(channel)?.text, "Robin is no longer available, so messages cannot be sent here.")
            model.draft = "Unsent words"
            XCTAssertFalse(model.canSend)
            XCTAssertFalse(model.canCreateSchedule)
            XCTAssertNil(model.stickerDestination(inThread: false))
            XCTAssertFalse(model.canReceiveConversationFileDrop())
            XCTAssertFalse(model.canPin(post)); XCTAssertFalse(model.canForward(post)); XCTAssertFalse(model.canRemind(post))
            await model.send()
            XCTAssertFalse(server.calls.contains { $0.hasSuffix(".create") }, "Nothing may be sent")
            XCTAssertEqual(model.draft, "Unsent words")
            XCTAssertTrue(model.canAct(on: post), "Saving and copying stay available")
            XCTAssertFalse(model.canOpenOrStartThread(post))
            XCTAssertTrue(model.canOpenOrStartThread(try XCTUnwrap(model.posts.last)), "Existing replies stay readable")
            await model.openThread(try XCTUnwrap(model.posts.last))
            model.replyDraft = "Unsent reply"
            XCTAssertFalse(model.canReply)
            await model.sendReply()
            XCTAssertEqual(model.replyDraft, "Unsent reply")
            model.signOutLocally()
        }
    }

    func testReactivatingThePersonRestoresTheComposerAndDraft() async throws {
        let model = try await connected(peer: person(6, ["is_disabled": true]), channel: direct)
        model.draft = "Unsent words"
        XCTAssertFalse(model.canSend)
        try await server.wait("live") { model.liveStatus == .live }
        server.users = [SessionTestServer.me, person(6)]
        server.sockets.last?.push(#"42["client.user.update",{"user_id":6}]"#)
        try await server.wait("writable") { model.canSend }
        XCTAssertEqual(model.draft, "Unsent words")
    }

    func testABotNeedsAnOutgoingURL() async throws {
        for (value, writable): (Any?, Bool) in [(nil, false), (false, false), (0, false), (true, true), (1, true)] {
            var peer: [String: Any] = ["user_id": 6, "username": "build", "nickname": "Build bot", "type": "chatbot"]
            peer["has_url"] = value
            let model = try await connected(peer: peer, channel: bot, members: nil)
            model.draft = "Hello"
            XCTAssertEqual(model.canSend, writable, "has_url=\(String(describing: value))")
            XCTAssertEqual(model.readOnlyConversation(try XCTUnwrap(model.selectedChannel))?.text,
                           writable ? nil : "Build bot cannot receive messages yet because its outgoing URL is not set up.")
            model.signOutLocally()
        }
    }

    func testUnknownMembershipOrDirectoryStaysWritable() async throws {
        let unknownMembers = try await connected(peer: person(6, ["is_disabled": true]), channel: direct, members: [])
        XCTAssertNil(unknownMembers.readOnlyConversation(try XCTUnwrap(unknownMembers.selectedChannel)))
        unknownMembers.signOutLocally()

        let model = try await connected(peer: person(6), channel: direct)
        let channel = try XCTUnwrap(model.selectedChannel)
        server.users = [SessionTestServer.me]
        model.directory.removeAll { $0.user_id == 6 }
        model.handleLiveEvent(.init(name: "client.user.update", payload: .object(["user_id": .integer(6)])))
        XCTAssertFalse(model.directoryIsCurrent)
        XCTAssertNil(model.readOnlyConversation(channel), "A directory still loading says nothing about this person")
        try await server.wait("directory") { model.directoryIsCurrent }
        XCTAssertEqual(model.readOnlyConversation(channel)?.reason, .unavailable)
    }

    func testGroupsAndChannelsStayWritable() async throws {
        let model = try await connected(peer: person(6, ["is_disabled": true]), channel: direct, members: [10, 6, 7])
        XCTAssertTrue(model.selectedConversationIsWritable)
        model.selection = 23
        XCTAssertTrue(model.selectedConversationIsWritable)
    }

    func testTheExplanationTakesTheComposersPlace() async throws {
        let model = try await connected(peer: person(6, ["is_disabled": true]), channel: direct)
        model.draft = "Unsent words"
        for style in [ChatAppearanceStyle.light, .dark] {
            let view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
                .environment(\.nativeChatStyle, style).preferredColorScheme(style.colorScheme)
            _ = try await renderEvidence(view, name: "session-read-only-\(style)", width: 900, height: 640)
        }
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        host.layoutSubtreeIfNeeded()
        func editors(_ view: NSView) -> Int {
            ((view as? NSTextView)?.isEditable == true ? 1 : 0) + view.subviews.reduce(0) { $0 + editors($1) }
        }
        XCTAssertEqual(editors(host), 0, "No composer may accept typing")
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        for _ in 0..<20 where editors(host) == 0 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertGreaterThan(editors(host), 0, "The composer returns in a writable conversation")
        XCTAssertEqual(model.drafts[31], "Unsent words")
    }
}
