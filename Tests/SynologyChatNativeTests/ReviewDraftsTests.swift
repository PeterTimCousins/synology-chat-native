import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// One order for quitting, and no typed text lost, misplaced or asked about twice. Nothing leaves this process.
@MainActor final class ReviewDraftsTests: XCTestCase {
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
    private func encrypted(draftStore: NativeDraftStore? = nil) async throws -> (NativeChatPreviewModel, SessionTestServer) {
        let keys = try keys(), server = SessionTestServer()
        server.users[0]["user_props"] = ["key_pair": ["public_key": keys.publicKey, "private_key_enc": keys.wrappedPrivateKey]]
        server.channels.append(SessionTestServer.channel(25, type: "private", more: ["encrypted": true, "channel_key_enc": keys.wrappedChannelKey]))
        let (model, _) = try await connected(server, draftStore: draftStore)
        try model.unlockEncryption(password: keys.password)
        model.selection = 25; model.loadSelection(); await model.historyTask?.value
        return (model, server)
    }
    private func files(_ names: String...) throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("review-drafts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return try names.map { name in
            let file = folder.appendingPathComponent(name)
            try Data("Synthetic \(name)".utf8).write(to: file)
            return file
        }
    }
    private func review(_ model: NativeChatPreviewModel, _ names: [String] = ["a.txt", "b.txt"], inThread: Bool = false) throws -> NativeAttachmentBatch {
        model.stageAttachments(try names.flatMap { try files($0) }, inThread: inThread)
        return try XCTUnwrap(model.attachmentBatch)
    }
    private func post(_ row: [String: Any]) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row))
    }
    private func channel(_ id: Int, name: String) throws -> ChatChannel {
        try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: SessionTestServer.channel(id, more: ["name": name])))
    }
    /// Answers each question in turn and returns their titles.
    private func quit(_ model: NativeChatPreviewModel, _ answers: Bool..., accepted: Bool, file: StaticString = #filePath, line: UInt = #line) -> [String] {
        var asked: [String] = [], left = answers
        let result = NativeMessageEditExitPrompt.confirmEditorExit(model: model, action: .quit) {
            asked.append($0.messageText)
            return !left.isEmpty && left.removeFirst() ? .alertSecondButtonReturn : .alertFirstButtonReturn
        }
        XCTAssertEqual(result, accepted, file: file, line: line)
        return asked
    }
    private let textQuestion = "Quit and remove your unsent text?"

    // MARK: Quitting

    func testACaptionInAnEncryptedReviewIsAskedAboutOnce() async throws {
        for inThread in [false, true] {
            let (model, _) = try await encrypted(draftStore: NativeDraftStore())
            if inThread { model.threadRoot = try post(SessionTestServer.post(250, in: 25)) }
            let batch = try review(model, ["a.txt"], inThread: inThread)
            XCTAssertEqual(batch.rootID, inThread ? 250 : nil)
            batch.caption(batch.items[0].id, text: "secret")
            XCTAssertEqual(quit(model, false, accepted: false), [textQuestion])
            XCTAssertTrue(model.attachmentBatch === batch, "Cancel leaves the review open")
            XCTAssertEqual(quit(model, true, accepted: true), [textQuestion])
            model.dismissAttachmentBatch(); model.closeThread()
            XCTAssertEqual(inThread ? model.threadDrafts[250] : model.drafts[25], "secret")
            XCTAssertEqual(quit(model, accepted: true), [], "The same quit is reviewed twice, but the caption only moved")
        }
    }
    func testAQuitCalledOffAtTheLastQuestionGrantsNothing() async throws {
        let server = SessionTestServer(), data = NativeSyntheticClipboardImage.data
        server.extraAPIs = ["SYNO.Chat.Post.File"]
        server.posts[23] = [SessionTestServer.post(231, in: 23).merging(["type": "file", "file_props": ["id": 231, "name": "a.png", "size": data.count, "is_image": true] as [String: Any]]) { $1 }]
        server.files = [231: data]
        let (model, _) = try await connected(server)
        let place = try files("old.png")[0].deletingLastPathComponent().appendingPathComponent("saved.png")
        server.holds = { call, _ in call == "SYNO.Chat.Post.File.get" }
        let picture = try XCTUnwrap(model.posts.first)
        let save = Task { await model.saveAttachment(picture, chooseDestination: { _ in place }) }
        try await server.wait("downloading") { model.downloadHistory.first?.state == .transferring }
        model.snippetDrafts["23:0"] = .init(content: "let a = 1")
        model.beginMessageEditing(owner: UUID(), post: picture) { "Changed" }
        let edit = "Quit without saving your message edit?", download = "Quit while a file is downloading?", upload = "Quit while a file is uploading?"
        XCTAssertEqual(quit(model, true, true, false, accepted: false), [edit, textQuestion, download])
        XCTAssertTrue(model.isEditingMessage, "Nothing is discarded before the last answer")
        model.endMessageEditing(owner: try XCTUnwrap(model.activeMessageEditor))
        model.uploading = true
        XCTAssertEqual(quit(model, true, false, accepted: false), [upload, download])
        server.holds = nil; await save.value
        XCTAssertEqual(quit(model, false, accepted: false), [upload])
        model.uploading = false
        XCTAssertEqual(quit(model, false, accepted: false), [textQuestion])
        // The second review of an accepted quit can still be refused for something new.
        XCTAssertEqual(quit(model, true, accepted: true), [textQuestion])
        model.snippetDrafts["24:0"] = .init(content: "new")
        XCTAssertEqual(quit(model, false, accepted: false), [textQuestion])
        model.snippetDrafts["24:0"] = nil
        XCTAssertEqual(quit(model, false, accepted: false), [textQuestion])
    }
    func testAnUnchangedCopyOfALongMessageIsNotUnsentText() async throws {
        let server = SessionTestServer()
        server.users.append(["user_id": 11, "username": "other", "nickname": "Other", "type": "human", "human_type": "dsm"])
        let (model, _) = try await connected(server)
        let text = String(repeating: "long ", count: 1000)
        let recovery = try XCTUnwrap(NativeLongMessageSnippetRecovery(text: text, accountGeneration: model.accountGeneration, channelID: 23, rootID: nil))
        let changed = NativeSnippetDraft(content: text + "x")
        model.retainLongMessageSnippet(recovery, draft: changed)
        XCTAssertEqual(quit(model, false, accepted: false), [textQuestion])
        model.retainLongMessageSnippet(recovery, draft: NativeSnippetDraft(content: text))
        XCTAssertFalse(model.hasUnsentDrafts); XCTAssertEqual(quit(model, accepted: true), [])
        model.retainLongMessageSnippet(recovery, draft: changed)
        await server.connect(model)
        XCTAssertTrue(model.hasUnsentDrafts, "The same person can go on")
        await server.connect(model, username: "other")
        XCTAssertTrue(model.connected); XCTAssertFalse(model.hasUnsentDrafts)
        model.retainLongMessageSnippet(recovery, draft: changed)
        model.signOutLocally()
        XCTAssertFalse(model.hasUnsentDrafts)
    }
    func testAScheduleWindowThatOnlyCopiedTheMessageIsNotUnsentText() async throws {
        let (model, _) = try await connected(draftStore: NativeDraftStore())
        var copy = ChatScheduleDraft(message: "Hello", date: Date().addingTimeInterval(7200))
        copy.sourceComposerText = "Hello"
        model.retainScheduleDraft(copy, channelID: 23, entry: .messageDraft)
        XCTAssertFalse(model.hasUnsentDrafts); XCTAssertEqual(quit(model, accepted: true), [])
        copy.message = "Hello, written there"
        model.retainScheduleDraft(copy, channelID: 23, entry: .messageDraft)
        XCTAssertEqual(quit(model, false, accepted: false), [textQuestion])
    }

    // MARK: Edits

    func testAKeyChangeLeavesAnOrdinaryEditAlone() async throws {
        let (model, server) = try await encrypted()
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        var text = "Version A"
        let owner = UUID()
        model.beginMessageEditing(owner: owner, post: try XCTUnwrap(model.posts.first { $0.id == 231 })) { text }
        let pair = try ChatEncryptionManagement.generateKeyPair(password: "synthetic password 1", confirmation: "synthetic password 1")
        server.users[0]["user_props"] = ["key_pair": ["public_key": pair.public_key, "private_key_enc": pair.private_key_enc]]
        try await model.refreshUserProfiles()
        XCTAssertFalse(model.encryptionUnlocked)
        XCTAssertEqual(model.activeMessageEditor, owner); XCTAssertNil(model.recoveredThreadEdit)
        text = "Version B"
        model.channels.removeAll { $0.id == 23 }
        model.selection = 24; model.loadSelection()
        XCTAssertEqual(model.recoveredThreadEdit?.text, "Version B")
    }

    // MARK: Captions

    func testAMessageClearedFromItsFileStaysWhateverCaptionComesLater() async throws {
        let (model, _) = try await connected()
        for sends in [false, true] {
            model.draft = "Hello team"
            let batch = try review(model)
            batch.caption(batch.items[0].id, text: ""); batch.caption(batch.items[1].id, text: "Trip photos")
            batch.setSharesCaption(true)
            XCTAssertEqual(batch.sharedCaption, "Trip photos")
            if sends { model.sendAttachmentBatch(); XCTAssertEqual(model.draft, "Hello team") }
            else { model.dismissAttachmentBatch(); XCTAssertEqual(model.draft, "Trip photos\nHello team") }
        }
    }
    func testACaptionAddedAfterARefusalDoesNotReplaceTheMessage() async throws {
        let (model, _) = try await connected()
        for removes in [false, true] {
            model.draft = "Hello team"
            let batch = try review(model)
            batch.caption(batch.items[0].id, text: "")
            await batch.run(canContinue: { true }, send: { _ in throw ChatAPIError.server(409) }, received: { _, _ in })
            XCTAssertEqual(batch.queuedCount, 2)
            batch.caption(batch.items[0].id, text: "photo")
            if removes { model.removeAttachment(batch.items[0].id, from: batch) }
            model.dismissAttachmentBatch()
            XCTAssertEqual(model.draft, "photo\nHello team")
        }
    }
    func testACaptionForADeletedThreadIsOfferedLikeATypedReply() async throws {
        let (model, _) = try await connected()
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 230 }))
        let batch = try review(model, ["a.txt"], inThread: true)
        batch.caption(batch.items[0].id, text: "For the thread")
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(23), "post_id": .integer(230)])))
        XCTAssertNil(model.attachmentBatch); XCTAssertNil(model.threadRoot)
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(model.recoveredThreadEdit?.text, "For the thread")
        XCTAssertEqual(model.recoveredThreadEdit?.explanation, "The first message of this thread is gone. Your unsent reply is available to copy.")
    }
    func testRemovingAnotherFileKeepsTheDoubtAboutTheMessage() async throws {
        let (model, server) = try await connected()
        server.refusals["SYNO.Chat.Post.create"] = 117
        model.draft = "Hello"; await model.send()
        XCTAssertTrue(model.needsDeliveryCheck)
        let batch = try review(model)
        batch.caption(batch.items[1].id, text: "budget")
        model.removeAttachment(batch.items[1].id, from: batch)
        XCTAssertEqual(model.draft, "budget")
        model.dismissAttachmentBatch()
        XCTAssertEqual(model.draft, "Hello\nbudget")
        XCTAssertTrue(model.needsDeliveryCheck, "It may be in the conversation already")
    }

    // MARK: Names of lost conversations

    func testACaptionReturnedFromALostConversationNamesIt() async throws {
        let (model, _) = try await connected()
        let batch = try review(model, ["a.txt"])
        batch.caption(batch.items[0].id, text: "Words")
        model.channels.removeAll { $0.id == 23 }
        model.selection = 24
        XCTAssertEqual(model.recoveredThreadEdit?.explanation, "You can no longer open “Channel 23”. Your unsent message is available to copy.")
    }
    func testALostConversationHasItsLatestName() async throws {
        let server = SessionTestServer()
        server.users.append(["user_id": 11, "username": "other", "nickname": "Other", "type": "human", "human_type": "dsm"])
        let (model, _) = try await connected(server)
        func lose() -> String? {
            model.channels.removeAll { $0.id == 23 }
            model.selection = 24
            return model.recoveredThreadEdit?.lostConversation
        }
        model.draft = "Half a message"
        await server.connect(model)
        let index = try XCTUnwrap(model.channels.firstIndex { $0.id == 23 })
        model.channelNames[23] = nil
        model.channels[index] = try channel(23, name: "Beta")
        XCTAssertEqual(lose(), "Beta")
        // Another account can know something else under this number.
        server.channels[1] = SessionTestServer.channel(23, more: ["name": "Gamma"])
        await server.connect(model, username: "other")
        model.selection = 23; model.draft = "Mine"
        XCTAssertEqual(lose(), "Gamma")
    }

    // MARK: Polls

    private func poll(question: String, votes: Int) -> SessionTestServer {
        let server = SessionTestServer()
        let choices: [[String: Any]] = [["id": "a", "text": "Soup", "count": votes, "voters": votes > 0 ? [11] : [Int]()], ["id": "b", "text": "Salad", "count": 0, "voters": [Int]()]]
        var allowsAdding = false
        func row() -> [String: Any] {
            SessionTestServer.post(710, in: 23).merging(["type": "vote", "message": question, "props": ["vote": ["state": "open",
                "options": ["multiple": false, "anonymous": false, "add_option": allowsAdding, "expire_at": 0] as [String: Any], "choices": choices] as [String: Any]]]) { $1 }
        }
        server.extraAPIs = ["SYNO.Chat.Admin.Setting", "SYNO.Chat.Post.Vote"]
        server.posts = [23: [row()]]
        server.respond = { call, _ in
            switch call {
            case "SYNO.Chat.Admin.Setting.get": return ["allow_edit_message": true, "allow_edit_message_time_within_min": 0]
            case "SYNO.Chat.Post.Vote.get_choices": return ["choices": choices]
            case "SYNO.Chat.Post.Vote.set": allowsAdding = true; server.posts = [23: [row()]]; return [:]
            default: return nil
            }
        }
        return server
    }
    func testAPollWithVotesAndAQuestionOfTwoLinesCanStillBeChanged() async throws {
        let server = poll(question: "Lunch\ntoday?", votes: 1), (model, _) = try await connected(server)
        let shown = try XCTUnwrap(model.posts.first)
        try await server.wait("settings") { model.canManagePoll(shown) }
        var draft = ChatPollDraft(details: try await model.pollDetails(shown))
        draft.allowAdd = true
        let updated = try await model.updatePoll(shown, action: .edit(draft))
        XCTAssertTrue(updated.poll.options.add_option)
        draft.question = "Dinner?"
        do { _ = try await model.updatePoll(shown, action: .edit(draft)); XCTFail("People have voted on another question") }
        catch { XCTAssertTrue(error.localizedDescription.hasPrefix("Votes have arrived."), error.localizedDescription) }
    }
    func testARefreshDoesNotStopThePollEditorFromOpening() async throws {
        let server = poll(question: "Lunch?", votes: 0), (model, _) = try await connected(server)
        let shown = try XCTUnwrap(model.posts.first)
        var held = true, reached = false
        server.holds = { call, _ in
            guard call == "SYNO.Chat.Post.Vote.get_choices" else { return false }
            reached = true; return held
        }
        let reading = Task { try await model.pollDetailsForEditing(shown) }
        try await server.wait("reading") { reached }
        model.loadSelection(preservingThread: true, preservingViewport: true)
        held = false
        let details = try await reading.value
        XCTAssertEqual(details.post.message, "Lunch?")
    }
    func testAPersonPastedIntoAPollQuestionStaysAName() throws {
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        for plain in [false, true] {
            let field = NativeComposerText(text: .constant(""), selection: .constant(NSRange(location: 0, length: 0)), focused: .constant(false), label: "Question",
                                           mentionNames: [12: "annexample"], pastesPlainNames: plain, editorTarget: .init())
            let coordinator = field.makeCoordinator()
            let editor = try XCTUnwrap(field.makeComposerView(coordinator: coordinator).documentView as? NativeComposerText.ComposerTextView)
            XCTAssertTrue(NativeDraftPasteboard.write("@u:12", names: [12: "annexample"], to: board))
            XCTAssertTrue(editor.readSelection(from: board, type: .string))
            XCTAssertEqual(editor.string, "@annexample")
            XCTAssertEqual(NativeComposerTokens(editor.attributedString()).source, plain ? "@annexample" : "@u:12")
        }
    }
}
