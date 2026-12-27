import AppKit
import XCTest
@testable import SynologyChatNative

/// Text that was typed and not sent stays, comes back, or the person is asked first. Nothing leaves this process.
@MainActor final class SwarmDraftsTests: XCTestCase {
    private struct Keys: Decodable { let password, publicKey, wrappedPrivateKey, wrappedChannelKey: String }
    private func keys() throws -> Keys {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Keys.self, from: Data(contentsOf: url))
    }
    private func connected(_ configured: SessionTestServer? = nil, draftStore: NativeDraftStore? = nil) async throws -> (NativeChatPreviewModel, SessionTestServer) {
        let server = configured ?? SessionTestServer()
        if server.posts.isEmpty {
            server.posts = [23: [SessionTestServer.post(230, in: 23, replies: 1), SessionTestServer.post(231, in: 23)], 24: [SessionTestServer.post(240, in: 24)]]
        }
        let model = server.model(draftStore: draftStore)
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return (model, server)
    }
    private func encrypted(draftStore: NativeDraftStore? = nil) async throws -> (NativeChatPreviewModel, SessionTestServer, Keys) {
        let keys = try keys(), server = SessionTestServer()
        server.users[0]["user_props"] = ["key_pair": ["public_key": keys.publicKey, "private_key_enc": keys.wrappedPrivateKey]]
        server.channels.append(SessionTestServer.channel(25, type: "private", more: ["encrypted": true, "channel_key_enc": keys.wrappedChannelKey]))
        let (model, _) = try await connected(server, draftStore: draftStore)
        try model.unlockEncryption(password: keys.password)
        model.selection = 25; model.loadSelection(); await model.historyTask?.value
        return (model, server, keys)
    }
    private func root(_ model: NativeChatPreviewModel) throws -> ChatPost { try XCTUnwrap(model.posts.first { $0.id == 230 }) }
    private func deleted(_ id: Int64, in channel: Int64 = 23) -> ChatLiveEvent {
        .init(name: "client.post.delete", payload: .object(["channel_id": .integer(channel), "post_id": .integer(id)]))
    }
    /// The questions asked before quitting. Every one is answered with `Cancel`.
    private func questionsOnQuit(_ model: NativeChatPreviewModel, answer: NSApplication.ModalResponse = .alertFirstButtonReturn) -> [(title: String, text: String)] {
        var asked: [(String, String)] = []
        let quits = NativeMessageEditExitPrompt.confirmEditorExit(model: model, action: .quit) { asked.append(($0.messageText, $0.informativeText)); return answer }
        XCTAssertEqual(quits, asked.isEmpty || answer == .alertSecondButtonReturn)
        return asked
    }

    // MARK: Quitting

    func testAnOrdinaryQuitWithSavedDraftsDoesNotAsk() async throws {
        let (model, _) = try await connected(draftStore: NativeDraftStore())
        await model.openThread(try root(model))
        model.draft = "Half a message"; model.replyDraft = "Half a reply"
        XCTAssertTrue(questionsOnQuit(model).isEmpty)
        XCTAssertTrue(model.hasUnsentDrafts, "Signing out removes them")
    }
    func testQuittingAsksOnceAboutTextThatIsNotSaved() async throws {
        let (model, _) = try await connected(draftStore: NativeDraftStore())
        model.snippetDrafts[model.snippetDraftKey(channelID: 23, rootID: nil)] = NativeSnippetDraft(filename: "a.txt", content: "let a = 1")
        let asked = questionsOnQuit(model)
        XCTAssertEqual(asked.map(\.title), ["Quit and remove your unsent text?"])
        XCTAssertTrue(asked.first?.text.contains("Channel 23") == true)
        XCTAssertEqual(questionsOnQuit(model, answer: .alertSecondButtonReturn).count, 1)
        XCTAssertTrue(questionsOnQuit(model).isEmpty, "Quitting is reviewed twice, but asked once")
        model.snippetDrafts[model.snippetDraftKey(channelID: 24, rootID: nil)] = NativeSnippetDraft(filename: "b.txt", content: "new")
        XCTAssertEqual(questionsOnQuit(model).count, 1, "The answer did not cover this text")
    }
    func testQuittingWithChangesInAnOpenEditorAsks() async throws {
        let (model, _) = try await connected(draftStore: NativeDraftStore())
        let owner = UUID()
        model.setUnfinishedWork(.form, owner: owner)
        XCTAssertEqual(questionsOnQuit(model).count, 1)
        model.setUnfinishedWork(.openEditor, owner: owner)
        XCTAssertTrue(questionsOnQuit(model).isEmpty, "Nothing is left to lose")
        model.endUnfinishedWork(owner: owner)
    }
    func testEncryptedTextIsNeverSavedAndQuittingAsks() async throws {
        let store = NativeDraftStore(), (model, _, _) = try await encrypted(draftStore: store)
        model.draft = "secret"
        XCTAssertEqual(questionsOnQuit(model).count, 1)
        let scope = try XCTUnwrap(ChatNotificationAccountScope.make(account: SessionTestServer.account(), userID: 10))
        XCTAssertFalse(try store.activate(scope: scope).contains { $0.text.contains("secret") })
    }
    func testAnEncryptedReplyWaitingFromANotificationAsksBeforeQuitting() async throws {
        let (model, server, _) = try await encrypted(draftStore: NativeDraftStore())
        server.sockets.last?.cancel()
        try await server.wait("offline") { model.liveStatus != .live }
        let scope = try XCTUnwrap(ChatNotificationAccountScope.make(account: SessionTestServer.account(), userID: 10))
        for (channel, asks) in [(24, 0), (25, 1)] {
            let destination = try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": "\(channel)", "nativePostID": "1",
                                                                                   "nativeEncrypted": channel == 25 ? "1" : "0"]))
            model.replyFromNotification(destination, text: "On my way")
            XCTAssertEqual(questionsOnQuit(model).count, asks, "\(channel)")
        }
    }
    func testALongDraftIsSavedAndOneThatCannotBeSavedIsReported() async throws {
        let store = NativeDraftStore(), (model, _) = try await connected(draftStore: store)
        let scope = try XCTUnwrap(ChatNotificationAccountScope.make(account: SessionTestServer.account(), userID: 10))
        model.draft = String(repeating: "long ", count: 40_000)
        XCTAssertTrue(questionsOnQuit(model).isEmpty)
        XCTAssertEqual(try store.activate(scope: scope).first?.text, model.draft)
        model.draft = String(repeating: "x", count: NativeSnippetDraft.maximumBytes + 1)
        XCTAssertEqual(questionsOnQuit(model).count, 1)
        XCTAssertEqual(model.draftRecoveryNotice, "Some of your unsent text is too long to be saved on this Mac. Quitting removes it.")
    }

    // MARK: Text whose place is gone

    func testAReplyToADeletedThreadCanBeCopied() async throws {
        let (model, _) = try await connected()
        await model.openThread(try root(model))
        model.replyDraft = "Half a reply"
        XCTAssertFalse(model.threadEndedByItself)
        model.handleLiveEvent(deleted(230))
        XCTAssertNil(model.threadRoot)
        XCTAssertTrue(model.threadEndedByItself, "The keyboard must not go to the main box")
        let kept = try XCTUnwrap(model.recoveredThreadEdit)
        XCTAssertEqual(kept.text, "Half a reply")
        XCTAssertEqual(kept.explanation, "The first message of this thread is gone. Your unsent reply is available to copy.")
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        XCTAssertTrue(model.copyRecoveredThreadEdit(kept.id, to: board))
        XCTAssertEqual(board.string(forType: .string), "Half a reply")
        XCTAssertNil(model.recoveredThreadEdit)
        XCTAssertFalse(model.hasUnsentDrafts)
    }
    func testTextOfAConversationThatVanishedIsOfferedWithItsName() async throws {
        let (model, _) = try await connected(draftStore: NativeDraftStore())
        model.draft = "Half a message"
        let all = model.channels
        model.channels.removeAll { $0.id == 23 }
        model.selection = 24
        let kept = try XCTUnwrap(model.recoveredThreadEdit)
        XCTAssertEqual(kept.explanation, "You can no longer open “Channel 23”. Your unsent message is available to copy.")
        XCTAssertEqual(questionsOnQuit(model).count, 1, "It is no longer saved")
        model.channels = all
        XCTAssertNil(model.recoveredThreadEdit)
        XCTAssertEqual(model.drafts[23], "Half a message", "Nothing changes when the conversation comes back")
        model.channels.removeAll { $0.id == 23 }
        model.discardRecoveredThreadEdit(kept.id)
        XCTAssertNil(model.recoveredThreadEdit)
    }
    func testAnEditSurvivesLosingItsConversation() async throws {
        let (model, _) = try await connected()
        model.beginMessageEditing(owner: UUID(), post: try root(model)) { "A long correction" }
        model.channels.removeAll { $0.id == 23 }
        model.selection = 24; model.loadSelection()
        XCTAssertEqual(model.recoveredThreadEdit?.text, "A long correction")
        XCTAssertEqual(model.recoveredThreadEdit?.explanation, "You can no longer open “Channel 23”. Your unsaved edit is available to copy.")
    }
    func testAnEditOfAMessageThatARefreshNoLongerFindsKeepsItsText() async throws {
        let (model, server) = try await connected()
        let owner = UUID(), post = try XCTUnwrap(model.posts.first { $0.id == 231 })
        model.beginMessageEditing(owner: owner, post: post) { "A long correction" }
        server.posts[23]?.removeAll { $0["post_id"] as? Int == 231 }
        model.loadSelection(preservingViewport: true)
        await model.historyTask?.value
        XCTAssertTrue(model.editedMessageWasDeleted(owner: owner) || model.recoveredThreadEdit?.text == "A long correction")
        XCTAssertTrue(model.hasUnsentDrafts)
    }
    func testAKeyChangeHidesEncryptedTextUntilTheNextUnlock() async throws {
        let (model, server, keys) = try await encrypted()
        model.draft = "secret"
        let pair = try ChatEncryptionManagement.generateKeyPair(password: "synthetic password 1", confirmation: "synthetic password 1")
        server.users[0]["user_props"] = ["key_pair": ["public_key": pair.public_key, "private_key_enc": pair.private_key_enc]]
        try await model.refreshUserProfiles()
        XCTAssertFalse(model.encryptionUnlocked)
        XCTAssertNil(model.drafts[25])
        XCTAssertNil(model.recoveredThreadEdit)
        XCTAssertTrue(model.visibleNotices.contains { $0.kind == .encryptionKey && $0.text.hasSuffix("Your unsent text comes back after you unlock.") })
        XCTAssertTrue(model.hasUnsentDrafts)
        server.users[0]["user_props"] = ["key_pair": ["public_key": keys.publicKey, "private_key_enc": keys.wrappedPrivateKey]]
        try await model.refreshUserProfiles()
        try model.unlockEncryption(password: keys.password)
        XCTAssertEqual(model.drafts[25], "secret")
        // Locking is the person's own choice, and it was asked about before.
        XCTAssertTrue(model.hasUnsentEncryptedText)
        model.lockEncryption()
        try model.unlockEncryption(password: keys.password)
        XCTAssertNil(model.drafts[25])
    }

    // MARK: Sending the right text

    func testCommandReturnSendsOnlyTheBoxThatHasTheKeyboard() {
        func box(_ thread: Bool, _ reply: Bool, _ composer: Bool, _ other: Bool) -> String {
            let box = NativeChatPreviewModel.boxToSend(threadIsOpen: thread, replyFocused: reply, composerFocused: composer, otherFieldFocused: other)
            return !box.sends ? "nothing" : box.inThread ? "reply" : "message"
        }
        XCTAssertEqual(box(true, true, false, true), "reply")
        XCTAssertEqual(box(true, false, false, false), "nothing")
        XCTAssertEqual(box(true, false, true, true), "message")
        XCTAssertEqual(box(false, false, true, true), "message")
        XCTAssertEqual(box(false, false, false, false), "message")
        XCTAssertEqual(box(false, false, false, true), "nothing", "Someone is typing in a search field")
    }
    func testAFailedMessageNamesItsConversationWhenAnotherOneIsOpen() async throws {
        let (model, server) = try await connected()
        server.refusals["SYNO.Chat.Post.create"] = 403
        var held = true
        server.holds = { call, _ in held && call == "SYNO.Chat.Post.create" }
        model.draft = "Hello"; model.submitMessage()
        try await server.wait("sending") { model.sending }
        model.selection = 24
        held = false
        try await server.wait("failed") { !model.sending }
        XCTAssertNil(model.error)
        let notice = try XCTUnwrap(model.visibleNotices.first { $0.kind == .delivery })
        XCTAssertTrue(notice.text.hasPrefix("Channel 23: "), notice.text)
        XCTAssertEqual(notice.leadsToChannelID, 23)
        XCTAssertEqual(model.drafts[23], "Hello"); XCTAssertEqual(model.draft, "")
    }
    func testAMessageThatIsShownAlreadyDoesNotComeBackWhenItsAnswerIsLost() async throws {
        let (model, server) = try await connected()
        var held = true
        server.holds = { call, _ in held && call == "SYNO.Chat.Post.create" }
        server.refusals["SYNO.Chat.Post.create"] = 117
        model.draft = "Hello"; model.submitMessage()
        try await server.wait("sending") { model.pendingMessages.first?.attempt != nil }
        model.draft = "Next, unfinished"
        var arrived = SessionTestServer.post(900, in: 23)
        arrived["message"] = "Hello"; arrived["create_at"] = Date().timeIntervalSince1970 * 1000
        model.posts.append(try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: arrived)))
        held = false
        try await server.wait("finished") { !model.sending }
        XCTAssertEqual(model.draft, "Next, unfinished")
        XCTAssertNil(model.error); XCTAssertFalse(model.needsDeliveryCheck)
    }
    func testAnArrivedMessageLeavesTheTextTypedAfterIt() async throws {
        let (model, server) = try await connected()
        server.refusals["SYNO.Chat.Post.create"] = 117
        model.draft = "Hello"; await model.send()
        XCTAssertTrue(model.needsDeliveryCheck)
        model.draft = "Hello\nand more"
        var arrived = SessionTestServer.post(900, in: 23)
        arrived["message"] = "Hello"; arrived["create_at"] = Date().timeIntervalSince1970 * 1000
        model.noteDeliveredMessages(in: [try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: arrived))])
        XCTAssertEqual(model.draft, "and more")
    }
    func testSchedulingStartsWithTheTextInTheMessageBox() async throws {
        let (model, _) = try await connected()
        model.draft = "Second"
        var old = ChatScheduleDraft(message: "First, changed", date: Date().addingTimeInterval(3600))
        old.sourceComposerText = "First"
        model.retainScheduleDraft(old, channelID: 23, entry: .messageDraft)
        XCTAssertNil(model.scheduleDraftToContinue(channelID: 23, entry: .messageDraft), "The window starts from the message box")
        XCTAssertEqual(model.retainedScheduleDraft(channelID: 23, entry: .independent)?.message, "First, changed", "Written only there, so it is kept")
        old.sourceComposerText = "Second"
        model.retainScheduleDraft(old, channelID: 23, entry: .messageDraft)
        XCTAssertEqual(model.scheduleDraftToContinue(channelID: 23, entry: .messageDraft), old)
    }

    // MARK: Forms

    func testAShortInterruptionKeepsAFormOpenWithAReason() async throws {
        let server = SessionTestServer()
        server.acls = ["channel_create", "channel_public"]
        let (model, _) = try await connected(server)
        var held = true
        server.holds = { call, _ in held && call == "SYNO.Chat.Misc.acl" }
        let creation = Task { try await model.createChannel(name: "typed-name", purpose: "", kind: .private) }
        try await server.wait("busy") { model.channelManagementBusy }
        model.liveStatus = .reconnecting
        held = false
        do { _ = try await creation.value; XCTFail("Created while offline") }
        catch { XCTAssertEqual(error.localizedDescription, "The connection was interrupted, so nothing was changed. Try again.") }
        XCTAssertFalse(server.calls.contains { $0.hasSuffix(".create") })
    }
    func testAnOpenEditIsTheStatedReason() async throws {
        let (model, _) = try await connected()
        model.beginMessageEditing(owner: UUID(), post: try root(model)) { "Changed" }
        XCTAssertFalse(model.canPerform(.newConversation)); XCTAssertFalse(model.canPerform(.newChannel))
        func reason(_ work: () async throws -> Void) async -> String? {
            do { try await work(); return nil } catch { return error.localizedDescription }
        }
        let opening = await reason { try await model.startConversation(with: [11]) }
        XCTAssertEqual(opening, "Finish editing the current message before opening a conversation.")
        let creating = await reason { _ = try await model.createChannel(name: "typed-name", purpose: "", kind: .private) }
        XCTAssertEqual(creating, opening)
        let closing = await reason { _ = try await model.prepareChannelClose(channelID: 23) }
        XCTAssertEqual(closing, "Finish editing your message first, then try again.")
        XCTAssertTrue(model.isEditingMessage)
        // The explanation belongs to the edit and goes with it.
        model.selectConversation(24)
        XCTAssertNotNil(model.error)
        model.endMessageEditing(owner: try XCTUnwrap(model.activeMessageEditor))
        XCTAssertNil(model.error)
    }
    func testTheTimeLimitForChangesFollowsTheServerAndIsNamed() async throws {
        let server = SessionTestServer()
        server.answers["SYNO.Chat.Misc.ntp"] = { _ in ["time": Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000] }
        let (model, _) = try await connected(server)
        var row = SessionTestServer.post(900, in: 23)
        row["create_at"] = Date().timeIntervalSince1970 * 1000
        let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row))
        model.posts.append(post)
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_edit_message": .bool(true), "allow_edit_message_time_within_min": .integer(5)])))
        try await server.wait("clock") { !model.canEditOrDeleteMessage(post) }
        XCTAssertTrue(model.timeToChangePassed(post), "The server is an hour ahead, so its five minutes are over")
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_edit_message": .bool(true), "allow_edit_message_time_within_min": .integer(90)])))
        XCTAssertFalse(model.timeToChangePassed(post)); XCTAssertTrue(model.canEditOrDeleteMessage(post))
    }
    func testClosingAConversationListsEveryUnsentText() async throws {
        let (model, _) = try await connected()
        await model.openThread(try root(model))
        model.draft = "Main"; model.replyDraft = "Reply"
        XCTAssertEqual(model.unsentDrafts(in: 23), ["Main", "Reply"])
        XCTAssertTrue(model.hasUnsentThreadReply(in: 23))
        XCTAssertTrue(model.unsentDrafts(in: 24).isEmpty)
    }
    func testRefreshingAProfileKeepsOnlyWhatWasTyped() {
        XCTAssertEqual(NativeProfileEditorView.refreshed("Typed", loaded: "Old", current: "Server"), "Typed")
        XCTAssertEqual(NativeProfileEditorView.refreshed("Old", loaded: "Old", current: "Server"), "Server")
        XCTAssertEqual(NativeProfileEditorView.refreshed("Typed", loaded: nil, current: "Server"), "Server", "Nothing was loaded, or it was just saved")
    }
    func testLockingLeavesOrdinaryArchivesAlone() async throws {
        let (model, _, _) = try await encrypted()
        func archive(_ encrypted: Bool) throws -> ChatArchive {
            try JSONDecoder().decode(ChatArchive.self, from: JSONSerialization.data(withJSONObject: [
                "archive_id": 1, "post_id_start": 1, "post_id_end": 2, "post_start": 1, "post_end": 2,
                "props": ["channel": SessionTestServer.channel(23, more: ["encrypted": encrypted]), "reason": "", "trigger_user_id": 10] as [String: Any]] as [String: Any]))
        }
        let ordinary = try archive(false), secret = try archive(true)
        let before = (model.archiveContentEpoch(of: ordinary), model.archiveContentEpoch(of: secret))
        model.lockEncryption()
        XCTAssertEqual(model.archiveContentEpoch(of: ordinary), before.0)
        XCTAssertNotEqual(model.archiveContentEpoch(of: secret), before.1)
    }
}
