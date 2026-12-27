import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Files upload in the background while the rest of the app stays free. Nothing leaves this process.
@MainActor final class NativeUploadQueueTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("uploads-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        UploadServer.reset()
    }
    override func tearDown() async throws {
        UploadServer.reset()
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
            try ChatAPIClient(session: session, network: network(SessionTestProtocol.self), makeAttachmentNetwork: { network(UploadServer.self) })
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

    func testTheRestOfTheAppStaysFreeWhileFilesUpload() async throws {
        let (model, server) = try await connected()
        model.draft = "See these"
        let batch = try send(model, try files("a.txt", "b.txt"))
        XCTAssertEqual(model.draft, "", "The text left with its file")
        XCTAssertFalse(model.sending); XCTAssertFalse(model.uploading); XCTAssertNil(model.unfinishedWork)
        try await server.wait("first upload") { UploadServer.held.count == 1 }
        XCTAssertEqual(model.uploads.jobs.map(\.state), [.uploading])

        model.draft = "Written meanwhile"
        XCTAssertTrue(model.canSend)
        await model.send()
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Post.create" }.count, 1)
        model.draft = "Not sent yet"
        model.selectConversation(24); model.draft = "Other conversation"
        XCTAssertTrue(model.uploads.jobs(channelID: 24, rootID: nil).isEmpty)
        XCTAssertEqual(model.uploads.jobs(channelID: 23, rootID: nil).count, 1)

        UploadServer.release()
        try await server.wait("second upload") { UploadServer.received.count == 2 }
        UploadServer.release()
        try await server.wait("done") { model.uploads.jobs.isEmpty }
        XCTAssertTrue(batch.finished)
        XCTAssertEqual(UploadServer.received.map(\.channel), ["23", "23"])
        XCTAssertEqual(UploadServer.received.map(\.file), ["a.txt", "b.txt"])
        XCTAssertEqual(UploadServer.received.map(\.message), ["See these", ""])
        XCTAssertEqual(model.selection, 24)
        XCTAssertEqual(model.draft, "Other conversation"); XCTAssertEqual(model.drafts[23], "Not sent yet")
        XCTAssertTrue(model.visibleNotices.isEmpty)
    }

    func testAThreadUploadKeepsItsThreadAndSecondBatchesWait() async throws {
        let (model, server) = try await connected()
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 230 }))
        model.replyDraft = "For the thread"
        _ = try send(model, try files("reply.txt"), inThread: true)
        XCTAssertEqual(model.replyDraft, "")
        try await server.wait("upload") { UploadServer.held.count == 1 }
        XCTAssertTrue(model.uploads.jobs(channelID: 23, rootID: 230).count == 1)
        model.closeThread()
        XCTAssertEqual(model.uploads.jobs(channelID: 23, rootID: nil).count, 1, "The conversation shows uploads of its threads")

        let second = try send(model, try files("main.txt"))
        model.selectConversation(24)
        let third = try send(model, try files("other.txt"))
        XCTAssertEqual(model.uploads.jobs.map(\.state), [.uploading, .waiting, .waiting])
        try await server.settle()
        XCTAssertEqual(UploadServer.received.count, 1, "One file at a time")
        for count in 2...3 { UploadServer.release(); try await server.wait("next") { UploadServer.received.count == count } }
        UploadServer.release()
        try await server.wait("done") { model.uploads.jobs.isEmpty }
        XCTAssertTrue(second.finished && third.finished)
        XCTAssertEqual(UploadServer.received.map { $0.channel + "/" + $0.thread }, ["23/230", "23/0", "24/0"])
    }

    func testCancellingKeepsTheFilesForReviewAndNothingIsRepeated() async throws {
        let (model, server) = try await connected()
        model.draft = "Caption"
        let batch = try send(model, try files("a.txt", "b.txt"))
        try await server.wait("upload") { UploadServer.held.count == 1 }
        XCTAssertNil(model.uploads.takeStopped(batch.id), "A running upload cannot be reviewed")
        model.uploads.cancel(batch.id)
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
        XCTAssertEqual(batch.unconfirmedCount, 1); XCTAssertEqual(batch.queuedCount, 1)
        XCTAssertEqual(model.draft, "", "The caption stays with its file in the review")
        try await server.settle()
        XCTAssertEqual(UploadServer.received.count, 1)

        model.reviewUploads(batch.id)
        XCTAssertTrue(model.attachmentBatch === batch); XCTAssertTrue(model.uploads.jobs.isEmpty)
        model.selectConversation(24)
        XCTAssertNil(model.attachmentBatch); XCTAssertEqual(model.uploads.jobs.first?.state, .stopped, "Leaving the conversation keeps the files")
        model.reviewUploads(batch.id); XCTAssertNil(model.attachmentBatch, "They are reviewed in their own conversation")
        model.selectConversation(23); model.reviewUploads(batch.id)
        model.sendAttachmentBatch()
        try await server.wait("rest") { UploadServer.received.count == 2 }
        UploadServer.release()
        try await server.wait("ended") { model.uploads.jobs.first?.state == .stopped }
        XCTAssertEqual(UploadServer.received.map(\.file), ["a.txt", "b.txt"], "The unconfirmed file is not sent again")

        model.draft = "Newer"
        model.reviewUploads(batch.id); model.discardAttachmentBatch()
        XCTAssertTrue(model.uploads.jobs.isEmpty)
        XCTAssertEqual(model.draft, "Caption\nNewer", "Text that was never confirmed comes back")
    }

    func testAFileStoppedPartWayWasCertainlyNotSent() async throws {
        let (model, server) = try await connected()
        // What had left when the person stopped it, and whether the conversation has to be checked.
        for (sent, uncertain) in [(Int64(16_000_000), false), (59_500_000, true), (60_000_000, true)] {
            model.draft = "Caption"; model.stageAttachments(try files("a.txt"), inThread: false)
            let batch = try XCTUnwrap(model.attachmentBatch)
            model.dismissAttachmentBatch(); model.draft = ""; batch.takenDraft = "Caption"
            model.uploads.add(batch, delivery: .init(readiness: { .ready }, send: { _, progress in
                progress(sent, 60_000_000)
                try await Task.sleep(nanoseconds: 60_000_000_000)
                throw URLError(.badServerResponse)
            }, received: { _, _ in }))
            try await server.wait("sending") { batch.items.first?.state == .sending }
            try await Task.sleep(nanoseconds: 20_000_000)
            model.uploads.cancel(batch.id)
            try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
            XCTAssertEqual(batch.unconfirmedCount, uncertain ? 1 : 0); XCTAssertEqual(batch.queuedCount, uncertain ? 0 : 1)
            let row = NativeUploadQueueRow(model: model, batch: batch, state: .stopped, progress: nil)
            XCTAssertEqual(row.title, uncertain ? "1 upload needs checking" : "1 file not sent")
            model.discardUploads(batch.id)
            XCTAssertTrue(model.uploads.jobs.isEmpty); XCTAssertEqual(model.draft, "Caption", "The text comes back")
        }
    }

    func testAFailureElsewhereLeadsBackToItsConversation() async throws {
        let (model, server) = try await connected()
        UploadServer.answers["a.txt"] = .lost
        let batch = try send(model, try files("a.txt", "b.txt"))
        model.selectConversation(24)
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
        XCTAssertEqual(UploadServer.received.count, 1); XCTAssertEqual(batch.unconfirmedCount, 1)
        XCTAssertEqual(model.visibleNotices.map(\.opensChannelID), [23])
        model.selectConversation(23)
        XCTAssertTrue(model.visibleNotices.isEmpty)
        model.selectConversation(24); XCTAssertEqual(model.visibleNotices.count, 1, "Still unresolved")
        model.selectConversation(23)
        model.reviewUploads(batch.id); model.discardAttachmentBatch()
        model.selectConversation(24); XCTAssertTrue(model.visibleNotices.isEmpty)
    }

    func testFilesWaitForTheConnectionWithoutRepeatingARefusedOne() async throws {
        let (model, server) = try await connected()
        UploadServer.answers["large.txt"] = .refused(409)
        let batch = try send(model, try files("large.txt", "b.txt", "c.txt"))
        try await server.wait("second") { UploadServer.received.count == 2 }
        model.liveStatus = .reconnecting
        UploadServer.release()
        try await server.wait("waiting") { model.uploads.jobs.first?.state == .waiting }
        XCTAssertEqual(batch.sentCount, 1)
        try await server.settle(); XCTAssertEqual(UploadServer.received.count, 2)
        model.liveStatus = .live
        try await server.wait("third") { UploadServer.received.count == 3 }
        UploadServer.release()
        try await server.wait("ended") { model.uploads.jobs.first?.state == .stopped }
        XCTAssertEqual(UploadServer.received.map(\.file), ["large.txt", "b.txt", "c.txt"])
        XCTAssertEqual(batch.unsentCount, 1); XCTAssertNotNil(batch.items[0].refusal)
    }

    func testSigningOutAndSigningInAgainStopUploads() async throws {
        let (model, server) = try await connected()
        model.draft = "Keep my words"
        _ = try send(model, try files("a.txt", "b.txt"))
        try await server.wait("upload") { UploadServer.held.count == 1 }
        await server.connect(model)
        XCTAssertTrue(model.uploads.jobs.isEmpty); XCTAssertEqual(UploadServer.cancelled, 1)
        XCTAssertEqual(model.drafts[23], "Keep my words")
        XCTAssertEqual(model.sessionNotices.map(\.kind), [.upload])
        try await server.wait("live") { model.liveStatus == .live }
        try await server.settle(); XCTAssertEqual(UploadServer.received.count, 1)

        model.selection = 23
        _ = try send(model, try files("c.txt"))
        try await server.wait("upload") { UploadServer.received.count == 2 }
        model.signOutLocally()
        XCTAssertTrue(model.uploads.jobs.isEmpty); XCTAssertTrue(model.drafts.isEmpty)
        try await server.wait("cancelled") { UploadServer.cancelled == 2 }
    }

    func testLosingTheConversationStopsOnlyItsUploads() async throws {
        let (model, server) = try await connected()
        model.draft = "Words"
        _ = try send(model, try files("a.txt"))
        model.selectConversation(24)
        let other = try send(model, try files("b.txt"))
        try await server.wait("upload") { UploadServer.held.count == 1 }
        model.channels.removeAll { $0.id == 23 }
        XCTAssertEqual(model.uploads.jobs.map(\.id), [other.id])
        XCTAssertEqual(model.visibleNotices.map(\.kind), [.upload])
        try await server.wait("next") { UploadServer.received.last?.channel == "24" }
        UploadServer.release()
        try await server.wait("done") { model.uploads.jobs.isEmpty }
        XCTAssertTrue(other.finished)
    }

    func testLockingEncryptionStopsEncryptedUploadsOnly() async throws {
        struct Keys: Decodable { let password, publicKey, wrappedPrivateKey, wrappedChannelKey: String }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let keys = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: url)), session = ChatEncryptionSession()
        let (model, server) = try await connected(encryption: session)
        try session.unlock(.init(public_key: keys.publicKey, private_key_enc: keys.wrappedPrivateKey), password: keys.password)
        model.channels.append(try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject:
            SessionTestServer.channel(25, more: ["encrypted": true, "channel_key_enc": keys.wrappedChannelKey]))))
        model.selection = 25; model.draft = "secret"
        _ = try send(model, try files("secret.txt"))
        model.selection = 23
        let plain = try send(model, try files("plain.txt"))
        try await server.wait("upload") { UploadServer.held.count == 1 }
        XCTAssertFalse(UploadServer.received[0].body.contains("secret"))
        XCTAssertNotNil(model.encryptionChangeBlockReason, "The key cannot change under a running upload")
        model.lockEncryption(reload: false)
        XCTAssertEqual(model.uploads.jobs.map(\.id), [plain.id]); XCTAssertNil(model.drafts[25])
        XCTAssertEqual(model.visibleNotices.map(\.kind), [.upload])
        try await server.wait("plain") { UploadServer.received.count == 2 }
        UploadServer.release()
        try await server.wait("done") { model.uploads.jobs.isEmpty }
    }

    func testANotificationOpensDuringAnUpload() async throws {
        let (model, server) = try await connected()
        _ = try send(model, try files("a.txt"))
        try await server.wait("upload") { UploadServer.held.count == 1 }
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": "24", "nativePostID": "240"])))
        XCTAssertEqual(model.selection, 24)
        XCTAssertNil(model.waitingNotificationNotice); XCTAssertEqual(model.uploads.jobs.map(\.state), [.uploading])
    }

    func testAConversationIsNotClosedOrArchivedDuringItsUpload() async throws {
        let server = SessionTestServer()
        server.channels[1] = SessionTestServer.channel(23, type: "private"); server.channels[2] = SessionTestServer.channel(24, type: "private")
        server.acls = ["channel_close", "channel_archive", "channel_create"]
        let (model, _) = try await connected(server)
        func allowed(_ id: Int64) throws -> [Bool] {
            let channel = try XCTUnwrap(model.channels.first { $0.id == id })
            return [model.canCloseChannel(channel), model.canArchiveHistory(channel)]
        }
        XCTAssertEqual(try allowed(23), [true, true])
        _ = try send(model, try files("a.txt"))
        XCTAssertEqual(try allowed(23), [false, false]); XCTAssertEqual(try allowed(24), [true, true])
    }

    func testQuittingAndSigningOutAskAboutUnsentFiles() async throws {
        let store = NativeDraftStore(), (model, server) = try await connected(draftStore: store)
        model.draft = "Caption"
        let batch = try send(model, try files("a.txt", "b.txt"))
        var asked: [String] = []
        func quit(_ answer: NSApplication.ModalResponse) -> Bool {
            NativeMessageEditExitPrompt.confirmEditorExit(model: model, action: .quit) { asked.append($0.messageText); return answer }
        }
        XCTAssertFalse(quit(.alertFirstButtonReturn))
        XCTAssertTrue(NativeMessageEditExitPrompt.confirmEditorExit(model: model, action: .closeWindow) { _ in XCTFail("Uploads go on without the window"); return .abort })
        try await server.wait("upload") { UploadServer.held.count == 1 }
        model.uploads.cancel(batch.id)
        try await server.wait("stopped") { !model.uploads.isActive }
        XCTAssertFalse(quit(.abort))
        XCTAssertEqual(asked, ["Quit while a file is uploading?", "Quit without sending these files?"])
        await NativeSignOutPrompt.signOut(model: model, removeSavedAccount: { _ in XCTFail("Not confirmed") }) { asked.append($0.messageText); return .alertFirstButtonReturn }
        XCTAssertEqual(asked.last, "Sign out before your files are sent?"); XCTAssertTrue(model.connected)
        XCTAssertTrue(quit(.alertSecondButtonReturn)); XCTAssertTrue(quit(.abort), "The same quit is reviewed twice")

        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        model.prepareForTermination()
        XCTAssertEqual(try store.activate(scope: scope).map(\.text), ["Caption"], "The text of an unsent file is still a draft")
    }

    func testAppMadeFilesLiveExactlyAsLongAsTheirOwnUpload() async throws {
        let (model, server) = try await connected()
        model.receiveComposerAttachment(.image(NativeSyntheticClipboardImage.data, "png"))
        await model.composerAttachmentTask?.value
        let batch = try XCTUnwrap(model.attachmentBatch), sent = try XCTUnwrap(batch.items.first?.localFile)
        XCTAssertTrue(sent.lastPathComponent.hasPrefix("Pasted Image "))
        model.sendAttachmentBatch()
        model.receiveComposerAttachment(.image(NativeSyntheticClipboardImage.data, "png"))
        await model.composerAttachmentTask?.value
        let other = try XCTUnwrap(model.attachmentBatch?.items.first?.localFile)
        model.dismissAttachmentBatch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sent.path), "Closing another review must not delete a queued picture")
        try await server.wait("upload") { UploadServer.held.count == 1 }
        XCTAssertEqual(UploadServer.received[0].file, sent.lastPathComponent)
        UploadServer.release()
        try await server.wait("done") { model.uploads.jobs.isEmpty }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))
    }

    func testRemovingTheFileWithTheCaptionReturnsItsText() async throws {
        let (model, server) = try await connected()
        UploadServer.answers = ["a.txt": .refused(409), "b.txt": .refused(409)]
        model.draft = "Words"
        model.stageAttachments(try files("a.txt", "b.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.caption(batch.items[0].id, text: "Better words")
        model.sendAttachmentBatch()
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
        model.reviewUploads(batch.id)
        model.removeAttachment(batch.items[0].id, from: batch)
        XCTAssertEqual(model.draft, "Better words")
        model.dismissAttachmentBatch()
        XCTAssertEqual(model.uploads.jobs.count, 1); XCTAssertEqual(model.draft, "Better words")
    }

    func testAServerProblemBeforeTheUploadKeepsEveryFileReady() async throws {
        let (model, server) = try await connected()
        let limit = server.answers["SYNO.Chat.Admin.Setting.get"]
        model.stageAttachments(try files("a.txt", "b.txt", "c.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        for item in batch.items { batch.caption(item.id, text: "About \(item.displayName)") }
        for code in [nil, 117] as [Int?] {
            server.answers["SYNO.Chat.Admin.Setting.get"] = { _ in ["file_size_limit": "unexpected"] }
            server.refusal = code
            model.sendAttachmentBatch()
            try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
            XCTAssertEqual(batch.items.map(\.state), [.queued, .queued, .queued])
            XCTAssertEqual(batch.items.map { $0.refusal != nil }, [true, false, false], "The first answer stops the rest")
            model.reviewUploads(batch.id); XCTAssertTrue(batch.canSend)
        }
        XCTAssertTrue(UploadServer.received.isEmpty)
        server.refusal = nil; server.answers["SYNO.Chat.Admin.Setting.get"] = limit
        model.sendAttachmentBatch()
        for count in 1...3 { try await server.wait("upload") { UploadServer.received.count == count }; UploadServer.release() }
        try await server.wait("done") { model.uploads.jobs.isEmpty }
        XCTAssertEqual(UploadServer.received.map(\.message), ["About a.txt", "About b.txt", "About c.txt"])
    }

    func testTextThatMayAlreadyBeSentKeepsItsWarningThroughAnUpload() async throws {
        let store = NativeDraftStore(), (model, server) = try await connected(draftStore: store)
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        model.draft = "Maybe sent"
        server.refusals["SYNO.Chat.Post.create"] = 117; await model.send(); server.refusals = [:]
        XCTAssertEqual(model.draft, "Maybe sent"); XCTAssertTrue(model.needsDeliveryCheck)
        UploadServer.answers["a.txt"] = .refused(409)
        let batch = try send(model, try files("a.txt"))
        XCTAssertEqual(model.draft, ""); XCTAssertFalse(model.needsDeliveryCheck)
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
        model.flushRecoverableDrafts()
        XCTAssertEqual(try store.activate(scope: scope).map { $0.attempt?.text }, ["Maybe sent"], "The saved draft keeps the warning too")
        model.reviewUploads(batch.id); model.discardAttachmentBatch()
        XCTAssertEqual(model.draft, "Maybe sent"); XCTAssertTrue(model.needsDeliveryCheck)

        // A confirmed file ends the doubt.
        UploadServer.answers = [:]
        let confirmed = try send(model, try files("b.txt", "c.txt"))
        try await server.wait("upload") { UploadServer.held.count == 1 }
        UploadServer.release()
        try await server.wait("second") { UploadServer.received.count == 3 }
        model.uploads.cancel(confirmed.id)
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
        model.reviewUploads(confirmed.id); model.discardAttachmentBatch()
        XCTAssertEqual(model.draft, ""); XCTAssertFalse(model.needsDeliveryCheck)
    }

    func testRemovingAFileWithTheSharedCaptionLeavesTheTextInOnePlace() async throws {
        for (words, unshared) in [("Words", false), ("Better words", false), ("Words", true)] {
            UploadServer.reset()
            let (model, server) = try await connected()
            UploadServer.answers = ["a.txt": .refused(409), "b.txt": .refused(409)]
            model.draft = "Words"
            model.stageAttachments(try files("a.txt", "b.txt"))
            let batch = try XCTUnwrap(model.attachmentBatch)
            batch.setSharesCaption(true); batch.setSharedCaption(words)
            model.sendAttachmentBatch()
            try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
            model.reviewUploads(batch.id)
            if unshared { batch.setSharesCaption(false) }
            model.removeAttachment(batch.items[0].id, from: batch)
            XCTAssertEqual(batch.items.map(\.caption), [words]); XCTAssertEqual(model.draft, "", "The other file still has the text")
            model.removeAttachment(batch.items[0].id, from: batch)
            XCTAssertEqual(model.draft, words, "Without any file it is a draft again")
        }
    }

    func testTheSharedCaptionLeavesTheComposerWithTheFileThatIsLeft() async throws {
        let (model, server) = try await connected()
        model.draft = "Words"
        model.stageAttachments(try files("a.txt", "b.txt"))
        let batch = try XCTUnwrap(model.attachmentBatch)
        batch.setSharesCaption(true)
        model.removeAttachment(batch.items[0].id, from: batch)
        XCTAssertEqual(model.draft, "Words")
        model.sendAttachmentBatch()
        XCTAssertEqual(model.draft, "")
        try await server.wait("upload") { UploadServer.held.count == 1 }
        XCTAssertEqual(UploadServer.received.map(\.message), ["Words"])
    }

    func testContinuingKeepsTextThatWasTypedAgain() async throws {
        let (model, server) = try await connected()
        UploadServer.answers["a.txt"] = .lost
        model.draft = "See these"
        let batch = try send(model, try files("a.txt", "b.txt"))
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
        model.draft = "See these"
        model.reviewUploads(batch.id)
        model.sendAttachmentBatch()
        try await server.wait("rest") { UploadServer.received.count == 2 }
        XCTAssertEqual(UploadServer.received.map(\.message), ["See these", ""])
        XCTAssertEqual(model.draft, "See these", "No file in this send has the text")
    }

    func testClosingAReviewKeepsTheWayBackToItsFiles() async throws {
        let (model, server) = try await connected()
        UploadServer.answers["a.txt"] = .lost
        let batch = try send(model, try files("a.txt", "b.txt"))
        model.selectConversation(24)
        try await server.wait("stopped") { model.uploads.jobs.first?.state == .stopped }
        model.selectConversation(23)
        model.reviewUploads(batch.id); XCTAssertTrue(model.attachmentBatch === batch); XCTAssertTrue(model.uploads.jobs.isEmpty)
        model.dismissAttachmentBatch()
        model.selectConversation(24)
        XCTAssertEqual(model.visibleNotices.map(\.opensChannelID), [23], "The files are still unsent")
        model.selectConversation(23)
        model.reviewUploads(batch.id); model.discardAttachmentBatch()
        XCTAssertTrue(model.sessionNotices.isEmpty)
    }

    func testTheReviewReadsTheLimitAndRemovesWhatCannotBeSent() async throws {
        let (model, _) = try await connected()
        let big = folder.appendingPathComponent("Big recording.mov"), empty = folder.appendingPathComponent("Empty.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: empty.path, contents: nil))
        try Data(count: 1024 * 1024 + 1).write(to: big)
        model.stageAttachments(try files("Plan.txt") + [big, empty])
        let batch = try XCTUnwrap(model.attachmentBatch)
        _ = try await renderEvidence(NativeAttachmentBatchView(model: model, batch: batch), name: "upload-review-sizes", width: 660, height: 560)
        XCTAssertEqual(batch.sizeLimit, 1024 * 1024, "The review itself reads the limit")
        XCTAssertEqual(batch.issueCount, 2); XCTAssertEqual(batch.queuedCount, 1)
        model.removeUnsendableAttachments(from: batch)
        XCTAssertEqual(batch.items.map(\.displayName), ["Plan.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: big.path))
    }

    func testUploadRowsAndReopenedReview() async throws {
        let (model, server) = try await connected()
        let failed = try send(model, try files("Budget.xlsx", "Notes.txt"))
        try await server.wait("upload") { UploadServer.held.count == 1 }
        model.uploads.cancel(failed.id)
        try await server.wait("stopped") { !model.uploads.isActive }
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 230 }))
        _ = try send(model, try files("A long recording name for the design review meeting.mov"), inThread: true)
        model.closeThread()
        _ = try send(model, try files("One.txt", "Two.txt", "Three.txt"))
        try await server.wait("second upload") { UploadServer.received.count == 2 }
        func row(_ job: NativeUploadQueue.Job) -> String { NativeUploadQueueRow(model: model, batch: job.batch, state: job.state, progress: nil).title }
        XCTAssertEqual(model.uploads.jobs.map(row), ["1 file not sent · 1 upload needs checking",
                                                     "Uploading A long recording name for the design review meeting.mov", "3 files waiting to upload"])
        let view = VStack(spacing: 0) { NativeUploadQueueView(model: model, channelID: 23); Spacer() }
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
        _ = try await renderEvidence(view, name: "upload-rows", width: 620, height: 170)
        model.reviewUploads(failed.id)
        _ = try await renderEvidence(NativeAttachmentBatchView(model: model, batch: failed), name: "upload-review-reopened", width: 660, height: 560)
        model.liveStatus = .offline
        XCTAssertEqual(row(try XCTUnwrap(model.uploads.jobs.last)), "3 files waiting for the connection")
    }
}

/// Takes multipart uploads and holds each answer until the test releases it.
private final class UploadServer: URLProtocol {
    enum Answer { case lost, refused(Int) }
    struct Upload { let channel, thread, message, file, body: String }
    static var received: [Upload] = []
    static var held: [UploadServer] = []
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
