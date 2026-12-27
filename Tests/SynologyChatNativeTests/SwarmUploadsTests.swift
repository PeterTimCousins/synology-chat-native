import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Text and files of a review are never lost or misplaced. Nothing leaves this process.
@MainActor final class SwarmUploadsTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-uploads-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        SwarmUploadServer.reset()
    }
    override func tearDown() async throws {
        SwarmUploadServer.reset()
        try? FileManager.default.removeItem(at: folder)
    }

    private func files(_ names: String...) throws -> [URL] {
        try names.map { name in
            let file = folder.appendingPathComponent(name)
            try Data("Synthetic \(name)".utf8).write(to: file)
            return file
        }
    }
    private func connected(_ configured: SessionTestServer? = nil, draftStore: NativeDraftStore? = nil,
                           encryption: ChatEncryptionSession? = nil) async throws -> (NativeChatPreviewModel, SessionTestServer) {
        let server = configured ?? SessionTestServer()
        server.extraAPIs = ["SYNO.Chat.Admin.Setting"]
        server.answers["SYNO.Chat.Admin.Setting.get"] = { _ in ["file_size_limit": 1] }
        server.posts = [23: [SessionTestServer.post(231, in: 23), SessionTestServer.post(230, in: 23, replies: 1)], 24: [SessionTestServer.post(240, in: 24)]]
        var texts = 400
        server.answers["SYNO.Chat.Post.create"] = { fields in
            texts += 1
            return ["post_id": texts, "channel_id": Int(fields["channel_id"] ?? "") ?? 0, "thread_id": Int(fields["thread_id"] ?? "") ?? 0,
                    "creator_id": 10, "type": "normal", "message": fields["message"] ?? "", "create_at": texts]
        }
        SessionTestProtocol.server = server
        func network(_ stub: URLProtocol.Type) -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [stub]
            return URLSession(configuration: config)
        }
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, encryption: encryption, makeClient: { session in
            try ChatAPIClient(session: session, network: network(SessionTestProtocol.self), makeAttachmentNetwork: { network(SwarmUploadServer.self) })
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in SessionTestSocket(greeting: nil) })
        }, draftStore: draftStore, notificationDefaults: nil)
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return (model, server)
    }
    private func send(_ model: NativeChatPreviewModel, _ files: [URL], inThread: Bool = false) throws -> NativeAttachmentBatch {
        model.stageAttachments(files, inThread: inThread)
        let batch = try XCTUnwrap(model.attachmentBatch)
        model.sendAttachmentBatch()
        XCTAssertNil(model.attachmentBatch, "The review closes as soon as its files are handed over")
        return batch
    }

    private func stopped(_ model: NativeChatPreviewModel, _ server: SessionTestServer) async throws {
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
    }
    private func encryptedModel() async throws -> NativeChatPreviewModel {
        struct Keys: Decodable { let password, publicKey, wrappedPrivateKey, wrappedChannelKey: String }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let keys = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: url)), session = ChatEncryptionSession()
        let (model, _) = try await connected(encryption: session)
        try session.unlock(.init(public_key: keys.publicKey, private_key_enc: keys.wrappedPrivateKey), password: keys.password)
        model.channels.append(try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject:
            SessionTestServer.channel(25, more: ["encrypted": true, "channel_key_enc": keys.wrappedChannelKey]))))
        model.selection = 25
        return model
    }

    // MARK: Who holds the text

    func testClosingAReviewWithoutTheFileThatHadTheMessageKeepsTheMessage() async throws {
        let (model, _) = try await connected()
        for leaves in [false, true] {
            model.draft = "Hello team"
            model.stageAttachments(try files("a.txt", "b.txt"))
            let batch = try XCTUnwrap(model.attachmentBatch)
            model.removeAttachment(batch.items[0].id, from: batch)
            XCTAssertEqual(model.draft, "Hello team")
            batch.caption(batch.items[0].id, text: "budget")
            if leaves { model.selectConversation(24); model.selectConversation(23) } else { model.dismissAttachmentBatch() }
            XCTAssertEqual(model.draft, "budget\nHello team")
        }
    }
    func testClosingAReviewReturnsEveryCaptionOnce() async throws {
        let (model, _) = try await connected()
        model.draft = "Hello"
        model.stageAttachments(try files("a.txt", "b.txt"))
        model.dismissAttachmentBatch()
        XCTAssertEqual(model.draft, "Hello", "Nothing was written")
        model.stageAttachments(try files("a.txt", "b.txt"))
        var batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[1].id, text: "budget")
        model.dismissAttachmentBatch()
        XCTAssertEqual(model.draft, "Hello\nbudget")
        // A changed copy replaces the text it came from, also when only its file is removed.
        model.draft = "Hello"
        model.stageAttachments(try files("a.txt", "b.txt"))
        batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[0].id, text: "Hello all")
        model.removeAttachment(batch.items[0].id, from: batch)
        XCTAssertEqual(model.draft, "Hello all")
        model.dismissAttachmentBatch()
        XCTAssertEqual(model.draft, "Hello all")
    }
    func testRemovingAnotherFileReturnsItsCaptionAndTheMessageIsStillSentOnce() async throws {
        let (model, server) = try await connected()
        model.draft = "Hello"
        model.stageAttachments(try files("a.txt", "b.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[1].id, text: "budget")
        model.removeAttachment(batch.items[1].id, from: batch)
        XCTAssertEqual(model.draft, "budget", "The file that is left has the rest")
        model.sendAttachmentBatch()
        try await server.wait("upload") { SwarmUploadServer.held.count == 1 }
        SwarmUploadServer.release()
        try await server.wait("done") { model.uploads.jobs.isEmpty }
        XCTAssertEqual(SwarmUploadServer.received.map(\.message), ["Hello"]); XCTAssertEqual(model.draft, "budget")
    }
    func testACaptionTypedInTheReviewReturnsWhenItsUploadIsDiscarded() async throws {
        let store = NativeDraftStore(), (model, server) = try await connected(draftStore: store)
        SwarmUploadServer.answers = ["a.txt": .refused(409), "b.txt": .refused(409), "c.txt": .refused(409)]
        for reviewed in [false, true] {
            model.draft = ""
            model.stageAttachments(try files("a.txt", "b.txt", "c.txt"))
            let batch = try XCTUnwrap(model.attachmentBatch)
            batch.caption(batch.items[0].id, text: "First"); batch.caption(batch.items[1].id, text: "Second")
            model.sendAttachmentBatch()
            try await stopped(model, server)
            XCTAssertEqual(model.draft, ""); XCTAssertTrue(model.hasUnsentDrafts)
            model.flushRecoverableDrafts()
            XCTAssertEqual(try store.activate(scope: XCTUnwrap(model.notificationRouting.activeScope)).map(\.text), ["First\nSecond"])
            if reviewed { model.reviewUploads(batch.id); model.discardAttachmentBatch() } else { model.discardUploads(batch.id) }
            XCTAssertEqual(model.draft, "First\nSecond")
        }
    }
    func testOnlyTheTextOfFilesThatWereNotSentReturns() async throws {
        let (model, server) = try await connected()
        SwarmUploadServer.answers = ["b.txt": .refused(409)]
        for (shared, expected) in [(false, "Second"), (true, "")] {
            model.draft = ""
            model.stageAttachments(try files("a.txt", "b.txt"))
            let batch = try XCTUnwrap(model.attachmentBatch)
            if shared { batch.setSharesCaption(true); batch.setSharedCaption("Together") }
            else { batch.caption(batch.items[0].id, text: "First"); batch.caption(batch.items[1].id, text: "Second") }
            model.sendAttachmentBatch()
            try await server.wait("upload") { SwarmUploadServer.held.count == 1 }
            SwarmUploadServer.release()
            try await stopped(model, server)
            model.discardUploads(batch.id)
            XCTAssertEqual(model.draft, expected)
        }
    }
    func testAMessageClearedFromTheCaptionStaysInTheComposer() async throws {
        let (model, server) = try await connected()
        model.draft = "Not for the file"
        model.stageAttachments(try files("a.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[0].id, text: "")
        model.sendAttachmentBatch()
        try await server.wait("upload") { SwarmUploadServer.held.count == 1 }
        SwarmUploadServer.release()
        try await server.wait("done") { model.uploads.jobs.isEmpty }
        XCTAssertEqual(SwarmUploadServer.received.map(\.message), [""]); XCTAssertEqual(model.draft, "Not for the file")
    }
    func testAMessageMovedToAnotherFileLeavesTheComposer() async throws {
        let (model, server) = try await connected()
        model.draft = "Words"
        model.stageAttachments(try files("a.txt", "b.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[0].id, text: ""); batch.caption(batch.items[1].id, text: "Words")
        model.sendAttachmentBatch()
        XCTAssertEqual(model.draft, "")
        try await server.wait("upload") { SwarmUploadServer.held.count == 1 }
        model.uploads.cancel(batch.id)
        try await stopped(model, server)
        model.discardUploads(batch.id)
        XCTAssertEqual(model.draft, "Words")
    }
    func testASharedCaptionHiddenByTheSeparateOnesReturns() async throws {
        let (model, _) = try await connected()
        model.draft = "Q3 pack"
        model.stageAttachments(try files("a.txt", "b.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.setSharesCaption(true); batch.setSharedCaption("Q3 pack, please review"); batch.setSharesCaption(false)
        model.dismissAttachmentBatch()
        XCTAssertEqual(model.draft, "Q3 pack\nQ3 pack, please review")
    }
    func testTextOfADeletedThreadIsOfferedAndStaysOutOfItsConversation() async throws {
        let (model, server) = try await connected()
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 230 }))
        SwarmUploadServer.answers["a.txt"] = .refused(409)
        model.replyDraft = "For the thread"
        let batch = try send(model, try files("a.txt"), inThread: true)
        try await stopped(model, server)
        model.closeThread()
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(23), "post_id": .integer(230)])))
        XCTAssertTrue(model.deletedPostIDs.contains(230))
        model.discardUploads(batch.id)
        XCTAssertEqual(model.draft, ""); XCTAssertEqual(model.recoveredThreadEdit?.text, "For the thread")
    }

    // MARK: The review

    func testAStoppedUploadOfAnotherThreadIsReviewedInTheMainWindow() async throws {
        let server = SessionTestServer()
        let (model, _) = try await connected(server)
        server.posts[23]?.append(SessionTestServer.post(229, in: 23, replies: 1))
        model.loadSelection(); await model.historyTask?.value
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 230 }))
        SwarmUploadServer.answers["a.txt"] = .refused(409)
        let batch = try send(model, try files("a.txt"), inThread: true)
        try await stopped(model, server)
        func windows() -> [Bool] { [false, true].map(model.presentsAttachmentReview) }
        XCTAssertEqual(windows(), [false, false])
        model.reviewUploads(batch.id); XCTAssertEqual(windows(), [false, true]); model.dismissAttachmentBatch()
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 229 }))
        model.reviewUploads(batch.id); XCTAssertEqual(windows(), [true, false])
        // Files for another place never take the place of these.
        model.stageAttachments(try files("main.txt"))
        XCTAssertEqual(model.attachmentBatch?.items.map(\.displayName), ["main.txt"]); XCTAssertEqual(windows(), [true, false])
        XCTAssertEqual(model.uploads.jobs.map(\.id), [batch.id])
    }
    func testFilesThatCouldNotBeReadCanBeSentAgainFromTheReview() async throws {
        let (model, server) = try await connected()
        let file = try files("a.txt")[0]
        model.stageAttachments([file])
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[0].id, text: "Mine")
        try FileManager.default.removeItem(at: file)
        model.sendAttachmentBatch()
        try await stopped(model, server)
        guard case .blocked = batch.items[0].state else { return XCTFail("\(batch.items[0].state)") }
        try Data("Back".utf8).write(to: file)
        model.reviewUploads(batch.id)
        XCTAssertTrue(batch.canSend); XCTAssertNotNil(batch.items[0].refusal); XCTAssertEqual(batch.items[0].caption, "Mine")
        model.sendAttachmentBatch()
        try await server.wait("upload") { SwarmUploadServer.held.count == 1 }
        XCTAssertEqual(SwarmUploadServer.received.map(\.message), ["Mine"])
    }
    func testAFullDiskIsNamed() {
        for error in [CocoaError(.fileWriteOutOfSpace) as Error, POSIXError(.ENOSPC)] {
            XCTAssertTrue(ChatAttachmentPreflightFailure(error).message.contains("Check available disk space."))
        }
        XCTAssertFalse(ChatAttachmentPreflightFailure(CocoaError(.fileReadNoSuchFile)).message.contains("disk space"))
    }
    func testAnUnconfirmedFileCanBeAddedAgain() async throws {
        let (model, server) = try await connected()
        SwarmUploadServer.answers["a.txt"] = .lost
        let file = try files("a.txt")
        let batch = try send(model, file)
        try await stopped(model, server)
        model.reviewUploads(batch.id)
        XCTAssertEqual(batch.unconfirmedCount, 1)
        model.stageAttachments(file); XCTAssertEqual(batch.items.count, 2); XCTAssertEqual(batch.queuedCount, 1)
        model.stageAttachments(file); XCTAssertEqual(batch.items.count, 2, "A file that still waits is not added twice")
    }
    func testAFolderChosenInTheReviewIsExplainedThere() async throws {
        let (model, _) = try await connected()
        model.stageAttachments(try files("a.txt"))
        let folder = try XCTUnwrap(folder)
        await model.chooseAttachment { _ in [folder] }
        XCTAssertNotNil(model.attachmentBatch?.validationError); XCTAssertNil(model.error)
    }

    // MARK: Connection

    func testFilesChosenWhileReconnectingAreKept() async throws {
        let (model, _) = try await connected(), file = try files("a.txt")
        await model.chooseAttachment { _ in model.liveStatus = .reconnecting; return file }
        XCTAssertEqual(model.attachmentBatch?.items.map(\.displayName), ["a.txt"])
        model.sendAttachmentBatch(); XCTAssertNotNil(model.attachmentBatch, "Sending waits for the connection")
        model.dismissAttachmentBatch(); model.liveStatus = .live
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 230 }))
        await model.chooseAttachment(inThread: true) { _ in model.liveStatus = .reconnecting; return file }
        XCTAssertEqual(model.attachmentBatch?.rootID, 230)
        model.dismissAttachmentBatch(); model.closeThread(); model.liveStatus = .live
        let picture = NativeSyntheticClipboardImage.data
        model.receiveComposerAttachment(.image(picture, "png")); model.liveStatus = .reconnecting
        await model.composerAttachmentTask?.value
        XCTAssertEqual(model.attachmentBatch?.items.count, 1)
        model.dismissAttachmentBatch(); model.liveStatus = .live
        model.captureScreenshot(capture: { await MainActor.run { model.liveStatus = .reconnecting }; return picture })
        await model.composerAttachmentTask?.value
        XCTAssertEqual(model.attachmentBatch?.items.count, 1)
    }
    func testTheRequestToWaitForAMessageEndsWithIt() async throws {
        let (model, _) = try await connected(), file = try files("a.txt")
        model.sending = true
        model.receiveComposerAttachment(.files(file)); XCTAssertNotNil(model.error)
        model.sending = false; XCTAssertNil(model.error)
        model.sending = true; model.error = "Something else"; model.sending = false
        XCTAssertEqual(model.error, "Something else")
    }

    // MARK: Leaving

    func testQuittingAsksAboutAStoppedUploadUnderReviewBeforeAnythingCloses() async throws {
        let (model, server) = try await connected()
        SwarmUploadServer.answers["a.txt"] = .refused(409)
        let batch = try send(model, try files("a.txt"))
        try await stopped(model, server)
        model.reviewUploads(batch.id)
        var asked = 0
        func quit(_ answer: NSApplication.ModalResponse) -> Bool {
            NativeMessageEditExitPrompt.confirmEditorExit(model: model, action: .quit) { _ in asked += 1; return answer }
        }
        XCTAssertFalse(quit(.alertFirstButtonReturn)); XCTAssertEqual(asked, 1)
        XCTAssertTrue(model.attachmentBatch === batch, "Keep Files leaves the review open")
        XCTAssertTrue(quit(.alertSecondButtonReturn))
        model.dismissAttachmentBatch()
        XCTAssertTrue(quit(.alertFirstButtonReturn)); XCTAssertEqual(asked, 2, "The second review of the same quit does not ask again")
    }
    func testLockingAsksBeforeEncryptedFilesAndCaptionsAreRemoved() async throws {
        let model = try await encryptedModel()
        model.stageAttachments(try files("a.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[0].id, text: "secret")
        model.sendAttachmentBatch()
        XCTAssertTrue(model.hasUnsentEncryptedText); XCTAssertTrue(model.hasUnsentEncryptedFiles)
        var asked: [String] = []
        NativeSignOutPrompt.lockEncryption(model: model) { asked.append($0.messageText); return .alertFirstButtonReturn }
        XCTAssertEqual(asked, ["Lock encrypted conversations before your files are sent?"]); XCTAssertEqual(model.uploads.jobs.count, 1)
        NativeSignOutPrompt.lockEncryption(model: model) { _ in .alertSecondButtonReturn }
        XCTAssertTrue(model.uploads.jobs.isEmpty); XCTAssertNil(model.drafts[25]); XCTAssertFalse(model.hasUnsentEncryptedText)
    }
    func testTheNoticeSaysThatPastedPicturesAreGone() async throws {
        let (model, server) = try await connected()
        for pasted in [false, true] {
            if pasted {
                model.receiveComposerAttachment(.image(NativeSyntheticClipboardImage.data, "png"))
                await model.composerAttachmentTask?.value
                model.sendAttachmentBatch()
            } else { _ = try send(model, try files("a.txt")) }
            await server.connect(model)
            XCTAssertEqual(model.sessionNotices.first { $0.kind == .upload }?.text.contains("no longer available"), pasted)
            try await server.wait("live") { model.liveStatus == .live }
            model.selection = 23
        }
    }

    // MARK: Dragging and scrolling

    func testAThreadDoesNotTakeBackItsOwnFiles() {
        let drop = NativeConversationDropContainer(content: .init(EmptyView())), board = NSPasteboard.withUniqueName()
        addTeardownBlock { board.releaseGlobally() }
        let own = NSPasteboardItem()
        own.setData(NativeSyntheticClipboardImage.data, forType: .png); own.setData(Data(), forType: .init(NativeConversationFileDropReader.ownDragType))
        board.writeObjects([own])
        drop.canReceive = { true }; drop.receive = { _ in XCTFail("Taken back"); return true }
        let drag = SyntheticFileDraggingInfo(board)
        XCTAssertEqual(drop.draggingEntered(drag), []); XCTAssertFalse(drop.performDragOperation(drag))
    }
    func testAFileDroppedOnSnippetCodeIsImportedAndNeverInsertedAsAPath() throws {
        let view = NativeCodeEditor.CodeTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)), file = try files("code.swift")[0]
        view.isEditable = true; view.string = "let a = 1"
        let board = NSPasteboard.withUniqueName(); addTeardownBlock { board.releaseGlobally() }
        let item = NSPasteboardItem(); item.setString(file.absoluteString, forType: .fileURL); board.writeObjects([item])
        let drag = SyntheticFileDraggingInfo(board)
        XCTAssertEqual(view.draggingEntered(drag), []); XCTAssertFalse(view.performDragOperation(drag))
        var dropped: [URL] = []
        view.dropFile = { dropped.append($0) }
        XCTAssertEqual(view.draggingEntered(drag), .copy); XCTAssertTrue(view.prepareForDragOperation(drag)); XCTAssertTrue(view.performDragOperation(drag))
        XCTAssertEqual(dropped.map(\.standardizedFileURL), [file.standardizedFileURL]); XCTAssertEqual(view.string, "let a = 1")
    }
    func testAFieldThatFitsPassesTheWheelToItsList() throws {
        final class List: NSScrollView { var received = 0; override func scrollWheel(with event: NSEvent) { received += 1 } }
        let list = List(frame: NSRect(x: 0, y: 0, width: 200, height: 200)), content = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 800))
        let field = NativeComposerText.SizingScroll(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        list.documentView = content; content.addSubview(field)
        field.documentView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -18, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        field.scrollWheel(with: wheel)
        XCTAssertEqual(list.received, 1)
    }

    // MARK: Copying

    func testCopyingAPictureNeverReplacesSomethingCopiedSince() async throws {
        let (model, server) = try await pictures()
        let first = try XCTUnwrap(model.posts.first { $0.id == 231 }), second = try XCTUnwrap(model.posts.first { $0.id == 232 })
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        server.holds = { call, _ in call == "SYNO.Chat.Post.File.get" }
        var copy = Task { await model.copyImage(first, to: board) }
        try await server.wait("copying") { model.imageCopy?.postID == 231 }
        board.clearContents(); board.setString("Newer", forType: .string)
        server.holds = nil; await copy.value
        XCTAssertEqual(board.string(forType: .string), "Newer"); XCTAssertNil(model.imageCopy); XCTAssertNil(model.error)
        server.holds = { call, _ in call == "SYNO.Chat.Post.File.get" }
        copy = Task { await model.copyImage(first, to: board) }
        try await server.wait("copying") { model.imageCopy?.postID == 231 }
        let newer = Task { await model.copyImage(second, to: board) }
        try await server.wait("copying") { model.imageCopy?.postID == 232 }
        server.holds = nil; await copy.value; await newer.value
        XCTAssertNotNil(board.data(forType: .png), "The last picture chosen is copied, whichever arrives first"); XCTAssertNil(model.imageCopy)
    }
    func testQuittingAsksOnceAboutADownload() async throws {
        let (model, server) = try await pictures()
        let post = try XCTUnwrap(model.posts.first { $0.id == 231 }), place = try XCTUnwrap(folder).appendingPathComponent("saved.png")
        server.holds = { call, _ in call == "SYNO.Chat.Post.File.get" }
        let save = Task { await model.saveAttachment(post, chooseDestination: { _ in place }) }
        try await server.wait("downloading") { model.downloadHistory.first?.state == .transferring }
        var asked: [String] = []
        func quit(_ answer: NSApplication.ModalResponse) -> Bool {
            NativeMessageEditExitPrompt.confirmEditorExit(model: model, action: .quit) { asked.append($0.messageText); return answer }
        }
        XCTAssertFalse(quit(.alertFirstButtonReturn)); XCTAssertTrue(quit(.alertSecondButtonReturn)); XCTAssertTrue(quit(.abort))
        XCTAssertEqual(asked, Array(repeating: "Quit while a file is downloading?", count: 2))
        server.holds = nil; await save.value
        XCTAssertTrue(quit(.abort)); XCTAssertEqual(asked.count, 2)
    }
    private func pictures() async throws -> (NativeChatPreviewModel, SessionTestServer) {
        let server = SessionTestServer(), data = NativeSyntheticClipboardImage.data
        server.extraAPIs = ["SYNO.Chat.Post.File"]
        server.posts[23] = [232, 231].map { SessionTestServer.post($0, in: 23).merging(["type": "file", "file_props": ["id": $0, "name": "\($0).png", "size": data.count, "is_image": true] as [String: Any]]) { $1 } }
        server.files = [231: data, 232: data]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return (model, server)
    }
}

/// Takes multipart uploads and holds each answer until the test releases it.
private final class SwarmUploadServer: URLProtocol {
    enum Answer { case lost, refused(Int) }
    struct Upload { let channel, thread, message, file, body: String }
    static var received: [Upload] = []
    static var held: [SwarmUploadServer] = []
    static var cancelled = 0
    /// By filename. Every other upload is held.
    static var answers: [String: Answer] = [:]
    static func reset() { received = []; held = []; cancelled = 0; answers = [:] }
    /// Answers what is held with a receipt.
    static func release() { let waiting = held; held = []; waiting.forEach { $0.confirm() } }
    private var upload: Upload?
    private var id = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; bytes.append(contentsOf: buffer.prefix(n)) }
        }
        let body = String(decoding: bytes, as: UTF8.self)
        func field(_ name: String) -> String {
            guard let start = body.range(of: "name=\"\(name)\"\r\n\r\n"), let end = body[start.upperBound...].range(of: "\r\n--") else { return "" }
            return String(body[start.upperBound..<end.lowerBound])
        }
        let file = body.range(of: "filename=\"").map { String(body[$0.upperBound...].prefix { $0 != "\"" }) } ?? ""
        let upload = Upload(channel: field("channel_id"), thread: field("thread_id"), message: field("message"), file: file, body: body)
        DispatchQueue.main.async { [self] in
            Self.received.append(upload)
            self.upload = upload; id = 300 + Self.received.count
            switch Self.answers[file] {
            case .lost?: client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            case .refused(let code)?: finish(["success": false, "error": ["code": code]])
            case nil: Self.held.append(self)
            }
        }
    }
    private func confirm() {
        guard let upload else { return }
        finish(["success": true, "data": ["post_id": id, "channel_id": Int(upload.channel) ?? 0, "thread_id": Int(upload.thread) ?? 0, "creator_id": 10,
            "type": "file", "message": upload.message, "create_at": id, "file_props": ["name": upload.file]] as [String: Any]])
    }
    private func finish(_ value: [String: Any]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: value))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        DispatchQueue.main.async { [self] in
            if let index = Self.held.firstIndex(where: { $0 === self }) { Self.held.remove(at: index); Self.cancelled += 1 }
        }
    }
}
