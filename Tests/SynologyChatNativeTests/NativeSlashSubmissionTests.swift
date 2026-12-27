import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Commands submitted with Return or Send, and the replies shown in their conversation.
@MainActor final class NativeSlashSubmissionTests: XCTestCase {
    private static func integration(_ id: Int, _ command: String) -> [String: Any] {
        ["user_id": id, "nickname": command, "type": "bot", "bot_type": "slash", "is_disabled": false,
         "slash_props": ["cmd": command, "description": "Synthetic command", "usage": "/\(command) city", "url": "https://never-called.invalid/\(id)"]]
    }
    private var opened: [URL] = []

    private func server(reply: String = "Sunny in *Oslo*") -> SessionTestServer {
        let server = SessionTestServer()
        server.users = [SessionTestServer.me, Self.integration(3, "weather")]
        server.members = [23: [10], 24: [10]]
        server.extraAPIs = ["SYNO.Chat.Webhook.Slash"]
        server.answers["SYNO.Chat.Webhook.Slash.execute"] = { _ in ["message": reply] }
        return server
    }
    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        let model = server.model()
        model.openHelpPage = { [weak self] in self?.opened.append($0); return true }
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23
        return model
    }
    private func executes(_ server: SessionTestServer) -> Int { server.calls.filter { $0 == "SYNO.Chat.Webhook.Slash.execute" }.count }
    private func finish(_ server: SessionTestServer, _ model: NativeChatPreviewModel) async throws {
        try await server.wait("command finished") { model.submittedSlashCommand == nil && !model.slashBusy }
    }

    func testReturnRunsACompleteServerCommandOnceAndShowsItsReplyInTheConversation() async throws {
        let server = server(), model = try await connected(server)
        var wire: [String: String] = [:]
        server.answers["SYNO.Chat.Webhook.Slash.execute"] = { fields in
            wire = fields
            XCTAssertEqual(model.pendingSlashInvocations.count, 1, "The record is saved before the request")
            return ["message": "Sunny"]
        }
        model.draft = "/weather Oslo"
        model.submitMessage()
        XCTAssertEqual(model.draft, "", "The next key belongs to the next message")
        XCTAssertNotNil(model.runningSlashCommand(rootID: nil))
        model.submitMessage()
        try await finish(server, model)
        XCTAssertEqual(executes(server), 1)
        XCTAssertNil(model.slashCommandRequest, "No review window")
        XCTAssertEqual(wire["channel_id"], "23"); XCTAssertEqual(wire["user_id"], "3"); XCTAssertEqual(try JSONDecoder().decode(String.self, from: Data((wire["message"] ?? "").utf8)), "/weather Oslo")
        XCTAssertEqual(model.visibleSlashReplies(rootID: nil).map(\.text), ["Sunny"])
        XCTAssertEqual(model.visibleSlashReplies(rootID: nil).map(\.command), ["/weather Oslo"])
        XCTAssertFalse(try XCTUnwrap(model.slashReplies.first).failed)
        XCTAssertTrue(model.pendingSlashInvocations.isEmpty)
        XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.create"), "The reply is never sent")

        model.selection = 24
        XCTAssertTrue(model.visibleSlashReplies(rootID: nil).isEmpty, "The reply stays with its conversation")
        model.selection = 23
        model.dismissSlashReply(try XCTUnwrap(model.slashReplies.first).id)
        XCTAssertTrue(model.slashReplies.isEmpty)
        model.noteSlashReply(.init(channelID: 23, rootID: nil, command: "/weather", text: "Rain"))
        model.signOutLocally()
        XCTAssertTrue(model.slashReplies.isEmpty)
    }

    func testARefusalIsShownAndReturnsTheTextWithoutAnUncertainRecord() async throws {
        let server = server(), model = try await connected(server)
        server.answers["SYNO.Chat.Channel.list"] = { [weak server] _ in server?.refusal = 404; return ["channels": server?.channels ?? []] }
        model.draft = "/weather Oslo"
        await model.send()
        server.refusal = nil
        XCTAssertEqual(executes(server), 1)
        XCTAssertEqual(model.draft, "/weather Oslo")
        XCTAssertEqual(model.slashReplies.map(\.text), ["You do not have permission to do this."])
        XCTAssertTrue(try XCTUnwrap(model.slashReplies.first).failed)
        XCTAssertTrue(model.pendingSlashInvocations.isEmpty)
        server.answers["SYNO.Chat.Channel.list"] = nil
        try await server.settle()
        XCTAssertEqual(executes(server), 1, "Nothing is repeated automatically")
        await model.send()
        XCTAssertEqual(executes(server), 2, "The person can run it again")
        XCTAssertEqual(model.draft, "")
    }

    func testALostReplyReturnsTheTextAndTheNextReturnOpensTheReview() async throws {
        let server = server(), model = try await connected(server)
        // Without a network the command never leaves this Mac, so nothing needs a check.
        server.answers["SYNO.Chat.Channel.list"] = { [weak server] _ in server?.unreachable = true; return ["channels": server?.channels ?? []] }
        model.draft = "/weather Oslo"
        await model.send()
        server.unreachable = false; server.answers["SYNO.Chat.Channel.list"] = nil
        XCTAssertEqual(model.draft, "/weather Oslo")
        XCTAssertTrue(model.pendingSlashInvocations.isEmpty); XCTAssertEqual(executes(server), 0)
        model.slashReplies = []
        // 117 can also follow a command that ran.
        server.refusals["SYNO.Chat.Webhook.Slash.execute"] = 117
        await model.send()
        server.refusals = [:]
        XCTAssertEqual(model.draft, "/weather Oslo")
        XCTAssertEqual(model.pendingSlashInvocations.count, 1)
        XCTAssertTrue(try XCTUnwrap(model.slashReplies.first).text.contains("result is unknown"))
        let sent = executes(server)
        // Different spacing is still the same unconfirmed command.
        model.draft = "/weather Oslo "
        await model.send()
        XCTAssertNotNil(model.slashCommandRequest)
        XCTAssertEqual(model.draft, "/weather Oslo ")
        XCTAssertEqual(executes(server), sent)
    }

    func testAFailedCommandNeverReplacesNewerText() async throws {
        let server = server(), model = try await connected(server)
        server.answers["SYNO.Chat.Channel.list"] = { [weak server] _ in
            model.draft = "Newer text"; server?.refusal = 404; return ["channels": server?.channels ?? []]
        }
        model.draft = "/weather Oslo"
        await model.send()
        server.refusal = nil
        XCTAssertEqual(model.draft, "Newer text")
        XCTAssertEqual(model.slashReplies.map(\.command), ["/weather Oslo"], "The command can still be read and copied")
    }

    func testAMessageCanBeSentWhileACommandWaitsAndTheCommandKeepsItsConversation() async throws {
        let server = server(), model = try await connected(server)
        var allowed: Bool?, second: Bool?, channel: String?
        server.answers["SYNO.Chat.User.list"] = { [weak server] _ in
            guard model.submittedSlashCommand != nil else { return nil }
            model.draft = "Meanwhile"; allowed = model.canSend
            model.draft = "/weather Rome"; second = model.canSend
            model.draft = ""; model.selection = 24
            return ["users": server?.users ?? []]
        }
        server.answers["SYNO.Chat.Webhook.Slash.execute"] = { channel = $0["channel_id"]; return ["message": "Sunny"] }
        model.draft = "/weather Oslo"
        await model.send()
        XCTAssertEqual(allowed, true)
        XCTAssertEqual(second, false, "One command at a time")
        XCTAssertEqual(channel, "23")
        XCTAssertTrue(model.visibleSlashReplies(rootID: nil).isEmpty)
        model.selection = 23
        XCTAssertEqual(model.visibleSlashReplies(rootID: nil).count, 1)
    }

    func testAnUnavailableConversationKeepsTheCommandUnsent() async throws {
        let server = server(), model = try await connected(server)
        server.answers["SYNO.Chat.Channel.list"] = { _ in ["channels": [SessionTestServer.channel(23, more: ["is_closed": true])]] }
        model.draft = "/weather Oslo"
        await model.send()
        XCTAssertEqual(executes(server), 0)
        XCTAssertEqual(model.draft, "/weather Oslo")
        XCTAssertEqual(model.slashReplies.map(\.text), ["This conversation is not available, so the command was not run."])
        XCTAssertTrue(model.pendingSlashInvocations.isEmpty)
    }

    func testARemovedCommandOpensTheListInsteadOfBecomingAMessage() async throws {
        let server = server(), model = try await connected(server)
        let users = server.users
        server.answers["SYNO.Chat.User.list"] = { _ in ["users": [users[0]]] }
        model.draft = "/weather Oslo"
        await model.send()
        XCTAssertEqual(executes(server), 0)
        XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.create"))
        XCTAssertEqual(model.draft, "/weather Oslo")
        XCTAssertEqual(model.slashCommandRequest?.commands.map(\.name), ["help", "myphoto", "nickname"])
    }

    func testAnEncryptedConversationStillReviewsTheCommand() async throws {
        struct Fixture: Decodable { let password, publicKey, wrappedPrivateKey, wrappedChannelKey: String }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let server = server(), keys = ChatEncryptionSession()
        server.channels[1] = SessionTestServer.channel(23, type: "private", more: ["encrypted": true, "channel_key_enc": fixture.wrappedChannelKey])
        let model = server.model(encryption: keys)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        try keys.unlock(.init(public_key: fixture.publicKey, private_key_enc: fixture.wrappedPrivateKey), password: fixture.password)
        model.selection = 23
        model.draft = "/weather Oslo"
        XCTAssertTrue(model.canSend)
        model.submitMessage()
        try await server.wait("review") { model.slashCommandRequest != nil }
        XCTAssertEqual(executes(server), 0)
        XCTAssertEqual(model.draft, "/weather Oslo")
        XCTAssertNil(model.submittedSlashCommand)
    }

    func testReconnectingReturnsACommandWhoseAnswerCanNoLongerArrive() async throws {
        let server = server(), model = try await connected(server)
        server.answers["SYNO.Chat.User.list"] = { [weak server] _ in
            if model.submittedSlashCommand != nil {
                XCTAssertTrue(model.hasUnsentDrafts)
                Task { await model.connect(using: SessionTestServer.account()) }
            }
            return ["users": server?.users ?? []]
        }
        model.draft = "/weather Oslo"
        await model.send()
        try await server.wait("reconnected") { model.connected && model.liveStatus == .live && !model.connecting }
        XCTAssertEqual(executes(server), 0)
        XCTAssertNil(model.submittedSlashCommand)
        XCTAssertFalse(model.slashBusy)
        XCTAssertEqual(model.drafts[23], "/weather Oslo")
        XCTAssertEqual(model.slashReplies.map(\.text), ["The command was not run."])
    }

    func testHelpOpensTheSamePageAsTheHelpMenu() async throws {
        let server = server(), model = try await connected(server)
        model.draft = "/help"
        await model.send()
        XCTAssertEqual(opened, [MenuBuilder.helpPage])
        XCTAssertEqual(model.draft, "")
        XCTAssertNil(model.slashCommandRequest)
        XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.create"))
        model.openHelpPage = { _ in false }
        model.draft = "/help"
        await model.send()
        XCTAssertEqual(model.draft, "/help")
        XCTAssertEqual(model.error, "Chat Help could not be opened.")
    }

    func testAServerCommandNamedHelpRunsInsteadOfTheBuiltInOne() async throws {
        let server = server()
        server.users.append(Self.integration(4, "help"))
        let model = try await connected(server)
        model.draft = "/help"
        await model.send()
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(executes(server), 1)
    }

    func testNicknameAndPhotoOpenTheirEditorsDirectly() async throws {
        let server = server(), model = try await connected(server)
        model.draft = "/nickname Synthetic Name"
        await model.send()
        XCTAssertEqual(model.slashCommandRequest?.editor, .nickname("Synthetic Name"))
        XCTAssertEqual(model.draft, "/nickname Synthetic Name", "Kept until the name is saved")
        model.dismissSlashCommands()
        model.draft = "/nickname"
        await model.send()
        XCTAssertNotNil(model.slashCommandRequest)
        XCTAssertNil(model.slashCommandRequest?.editor, "Without a name the command window explains what to type")
        model.dismissSlashCommands()
        model.draft = "/myphoto"
        await model.send()
        XCTAssertEqual(model.slashCommandRequest?.editor, .photo)
        XCTAssertEqual(model.draft, "")
    }

    func testTextThatOnlyStartsLikeACommandIsReviewedAndKept() async throws {
        let server = server(), model = try await connected(server)
        let texts = ["/help/index.html is the page I meant", "/help me find the report", "/myphoto.png is in the shared folder",
                     "/myphoto is too dark", "/nickname.txt has the list", "/weather/today.csv is missing"]
        for text in texts {
            model.draft = text
            await model.send()
            XCTAssertEqual(model.draft, text)
            XCTAssertNotNil(model.slashCommandRequest, text)
            XCTAssertNil(model.slashCommandRequest?.editor, text)
            model.dismissSlashCommands()
        }
        model.draft = "/weather/today.csv is missing"
        model.submitMessage()
        XCTAssertNil(model.submittedSlashCommand)
        try await server.wait("review") { model.slashCommandRequest != nil }
        model.dismissSlashCommands()
        XCTAssertEqual(model.draft, "/weather/today.csv is missing")
        model.threadRoot = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: SessionTestServer.post(7, in: 23)))
        model.replyDraft = "/help/index.html"
        await model.sendReply()
        XCTAssertEqual(model.replyDraft, "/help/index.html")
        XCTAssertNotNil(model.slashCommandRequest)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(executes(server), 0)
        XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.create"))
        model.dismissSlashCommands(); model.threadRoot = nil

        for text in ["/help ", "/help\n"] { model.draft = text; await model.send(); XCTAssertEqual(model.draft, "") }
        XCTAssertEqual(opened.count, 2)
        model.draft = "/weather\nOslo"
        await model.send()
        XCTAssertEqual(executes(server), 1, "A new line separates the arguments too")
    }

    func testAReplyShowsItsCommandWithNamesInsteadOfTokens() async throws {
        let server = server()
        server.users.append(["user_id": 20, "username": "jordan", "nickname": "Jordan Lee", "type": "human", "human_type": "dsm"])
        let model = try await connected(server)
        model.draft = "/weather @u:20"
        await model.send()
        XCTAssertEqual(model.slashReplies.map(\.command), ["/weather @u:20"])
        let host = NSHostingView(rootView: NativeSlashReplies(model: model).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>(), shown: [String] = []
        while let item = pending.popLast() {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            let value: Any? = item.accessibilityValue?()
            shown += [item.accessibilityLabel?(), value as? String].compactMap { $0 }
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        XCTAssertTrue(shown.contains("/weather @jordan"), "\(shown)")
        XCTAssertFalse(shown.contains { $0.contains("@u:20") }, "\(shown)")
    }

    func testAThreadCommandShowsItsReplyInTheThreadAndTheConversation() async throws {
        let server = server(), model = try await connected(server)
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: SessionTestServer.post(7, in: 23)))
        model.threadRoot = root
        model.draft = "Main draft"; model.replyDraft = "/weather Oslo"
        await model.sendReply()
        XCTAssertEqual(model.replyDraft, ""); XCTAssertEqual(model.draft, "Main draft")
        XCTAssertEqual(executes(server), 1)
        XCTAssertEqual(model.visibleSlashReplies(rootID: 7).count, 1)
        XCTAssertEqual(model.visibleSlashReplies(rootID: 8).count, 0)
        XCTAssertEqual(model.visibleSlashReplies(rootID: nil).count, 1)
    }

    func testTheCommandWindowRunsWithCommandReturnAndLeavesTheReplyInTheConversation() async throws {
        let server = server(), model = try await connected(server)
        model.draft = "/weather Oslo"
        try await model.prepareSlashCommands(fromComposer: true)
        let request = try XCTUnwrap(model.slashCommandRequest)
        let host = NSHostingView(rootView: NativeSlashCommandView(model: model, request: request))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 570, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        let run = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(window.performKeyEquivalent(with: run))
        try await server.wait("reply") { !model.slashReplies.isEmpty && model.slashCommandRequest == nil }
        XCTAssertEqual(executes(server), 1)
        XCTAssertEqual(model.draft, "")
    }

    func testRepliesRenderBelowTheMessages() async throws {
        let server = server()
        server.posts[23] = [SessionTestServer.post(7, in: 23)]
        let model = try await connected(server)
        model.loadSelection(); await model.historyTask?.value
        model.noteSlashReply(.init(channelID: 23, rootID: nil, command: "/weather Oslo", text: "Sunny in *Oslo* until 18:00.\n- 21 °C\n- Light wind"))
        model.noteSlashReply(.init(channelID: 23, rootID: nil, command: "/weather Rome", text: "You do not have permission to do this.", failed: true))
        _ = try await renderEvidence(NativeChatPreviewView(model: model, appearancePreferences: NativeAppearancePreferences(defaults: nil)).usingNativeMessageViewport(),
                                     name: "slash-replies", width: 1000, height: 700)
    }
}
