import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// What the app says and keeps when the server refuses, the connection drops or a dialog closes early.
@MainActor final class NativeOutcomeAndRecoveryTests: XCTestCase {
    private var server = SessionTestServer()
    private func model(_ channels: [[String: Any]]? = nil) async throws -> NativeChatPreviewModel {
        server = SessionTestServer()
        server.channels = channels ?? [SessionTestServer.channel(23, type: "private", more: ["name": "design", "creator_id": 10, "is_star": false]), SessionTestServer.channel(24)]
        server.members = [23: [10, 11], 24: [10]]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }

    // MARK: A clear refusal is not an unknown outcome

    func testARefusedChangeSaysWhyAndCanBeTriedAgain() async throws {
        let model = try await model(), channel = try XCTUnwrap(model.channels.first { $0.id == 23 })
        server.refusals["SYNO.Chat.Channel.star"] = 105
        do { try await model.organizeConversation(channel, change: .star(true)); XCTFail("Refused change accepted") } catch { XCTAssertEqual((error as? ChatAPIError)?.isDefiniteRefusal, true) }
        XCTAssertTrue(model.unresolvedOrganization.isEmpty)
        XCTAssertTrue(model.canOrganizeConversation(channel, change: .star(true)))
    }
    func testALostAnswerStaysAnUnknownOutcome() async throws {
        let model = try await model(), channel = try XCTUnwrap(model.channels.first { $0.id == 23 })
        server.answers["SYNO.Chat.Channel.star"] = { [server] _ in server.unreachable = true; return [:] }
        do { try await model.organizeConversation(channel, change: .star(true)); XCTFail("Unconfirmed change accepted") } catch { }
        XCTAssertFalse(model.unresolvedOrganization.isEmpty)
    }
    func testDispatchingOnlyForgetsTheRequestAfterADefiniteRefusal() async {
        for (error, stays) in [(ChatAPIError.server(105), false), (.server(117), true), (.connection, true), (.invalidResponse, true)] {
            var dispatched = false
            _ = try? await NativeChatPreviewModel.dispatching(&dispatched) { throw error }
            XCTAssertEqual(dispatched, stays, "\(error)")
        }
    }
    func testAPersonWhoWasNeverAskedToBeRemovedIsReportedAsUnchanged() async throws {
        let model = try await model()
        server.unreachable = true
        do { try await model.removeMember(11, channelID: 23); XCTFail("Removed while offline") }
        catch { XCTAssertNotNil(ChatMemberRemoval.refusal(error), "\(error)") }
    }
    func testAnUploadThatNeverReachedTheServerStaysSafeToRepeat() async throws {
        _ = try await model()
        func network() -> URLSession { let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SessionTestProtocol.self]; return URLSession(configuration: config) }
        let api = try ChatAPIClient(session: SessionTestServer.account().session, network: network(), makeAttachmentNetwork: network)
        try await api.discover()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("outcome-" + UUID().uuidString + ".txt")
        try Data("Synthetic".utf8).write(to: file); addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        server.unreachable = true
        do { _ = try await api.uploadAttachment(channelID: 23, file: file, caption: "", connectionID: "synthetic", threadID: 0); XCTFail("Uploaded while offline") }
        catch { XCTAssertTrue(error is ChatAttachmentPreflightFailure, "\(error)") }
    }

    // MARK: Reconnecting

    func testLiveUpdatesStartByThemselvesAfterAFailedStart() async throws {
        let usual = NativeChatPreviewModel.liveStartRetryDelay
        NativeChatPreviewModel.liveStartRetryDelay = 30_000_000; defer { NativeChatPreviewModel.liveStartRetryDelay = usual }
        server = SessionTestServer(); server.version = ""
        let model = server.model(); addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        XCTAssertTrue(model.connected); XCTAssertEqual(model.liveStatus, .offline); XCTAssertNotNil(model.error)
        server.version = "1.0"
        try await server.wait("live") { model.liveStatus == .live }
        XCTAssertNil(model.error)
    }
    func testARefusedSessionOffersToSignInAgain() async throws {
        let notice = NativeSessionNotice(kind: .connection, text: "Synthetic", offersSignIn: true)
        XCTAssertTrue(notice.offersSignIn); XCTAssertFalse(NativeSessionNotice(kind: .saved, text: "Synthetic").offersSignIn)
    }
    private func destination(_ model: NativeChatPreviewModel, thread: String = "") throws -> ChatNotificationDestination {
        try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": try XCTUnwrap(model.notificationRouting.activeScope), "nativeChannelID": "24",
                                                             "nativePostID": "7", "nativeThreadID": thread]))
    }
    func testAReplyWrittenInANotificationBecomesADraftWhileOffline() async throws {
        let model = try await model(), target = try destination(model)
        model.liveStatus = .reconnecting
        model.replyFromNotification(target, text: "On my way")
        XCTAssertNil(model.drafts[24], "A short interruption is waited for")
        model.keepUnsentNotificationReplies()
        XCTAssertEqual(model.drafts[24], "On my way"); XCTAssertEqual(model.visibleNotices.last?.reply, target)
        model.keepUnsentNotificationReplies()
        XCTAssertEqual(model.drafts[24], "On my way", "Only once")
    }
    func testMarkAsReadFromANotificationWaitsForTheConnection() async throws {
        let model = try await model(), target = try destination(model)
        model.liveStatus = .reconnecting
        server.posts[24] = [SessionTestServer.post(7, in: 24)]; server.answers["SYNO.Chat.Channel.view"] = { _ in [:] }
        let before = server.calls.count
        await model.markNotificationRead(target)
        XCTAssertFalse(server.calls.dropFirst(before).contains("SYNO.Chat.Channel.view"))
        model.liveStatus = .live; model.resyncAfterConnection()
        try await server.wait("read") { server.calls.dropFirst(before).contains("SYNO.Chat.Channel.view") }
    }
    func testAPauseIsRememberedWhenTheServerCannotBeAsked() {
        let snooze = NativeSnoozeState(), now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(snooze.pausesAlerts(now: now))
        snooze.update(.init(notification_showmessage: true, notification_browser_active: true, notification_mute: false, snooze: 1_800_000_600_000,
                            snooze_schedule_enable: false, snooze_schedule_start: 0, snooze_schedule_end: 0), clock: .init(offset: 0), timeZone: nil)
        XCTAssertTrue(snooze.pausesAlerts(now: now)); XCTAssertFalse(snooze.pausesAlerts(now: now.addingTimeInterval(601)))
        snooze.reset()
    }

    // MARK: Text that must not get lost

    func testCaptionsOfAReviewThatWasNeverSentReturnToTheComposer() throws {
        let files = ["one.txt", "two.txt"].map { URL(fileURLWithPath: "/synthetic/" + $0) }
        let batch = NativeAttachmentBatch(files: files, caption: "Hello", channelID: 23, channelTitle: "design", rootID: nil, encrypted: false, keyEnvelope: nil)
        batch.setSharesCaption(true)
        XCTAssertNil(batch.writtenText, "Nothing new was written")
        batch.setSharedCaption("Hello, here are the plans")
        XCTAssertEqual(batch.writtenText, "Hello, here are the plans")
    }
    func testClosingTheReviewKeepsWhatWasWritten() async throws {
        let model = try await model()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("outcome-" + UUID().uuidString + ".txt")
        try Data("Synthetic".utf8).write(to: file); addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        model.draft = "Draft"
        model.stageAttachments([file])
        let batch = try XCTUnwrap(model.attachmentBatch)
        if batch.sharesCaption { batch.setSharedCaption("Plans for Monday") } else { batch.caption(batch.items[0].id, text: "Plans for Monday") }
        model.dismissAttachmentBatch()
        XCTAssertNil(model.attachmentBatch); XCTAssertEqual(model.draft, "Plans for Monday")
    }
    func testRefreshingChannelDetailsKeepsOnlyWhatThePersonChanged() throws {
        func channel(_ name: String, _ purpose: String) throws -> ChatChannel {
            try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: SessionTestServer.channel(23, more: ["name": name, "purpose": purpose])))
        }
        let before = try channel("design", "Old"), after = try channel("design-team", "New")
        var edited = ChatChannelDetailsDraft(channel: before); edited.purpose = "Mine"
        let kept = ChatChannelDetailsDraft(channel: after).keeping(edited, editedFrom: before)
        XCTAssertEqual(kept.name, "design-team"); XCTAssertEqual(kept.purpose, "Mine")
        XCTAssertEqual(ChatChannelDetailsDraft(channel: after).keeping(nil, editedFrom: nil), .init(channel: after))
    }
    func testLockingEncryptionAsksFirstOnlyWhenTextWouldBeLost() async throws {
        let model = try await model([SessionTestServer.channel(23, type: "private", more: ["encrypted": true, "channel_key_enc": "Synthetic"]), SessionTestServer.channel(24)])
        var asked = 0
        NativeSignOutPrompt.lockEncryption(model: model) { _ in asked += 1; return .alertFirstButtonReturn }
        XCTAssertEqual(asked, 0)
        model.selection = 23; model.draft = "Secret plans"
        XCTAssertTrue(model.hasUnsentEncryptedText)
        NativeSignOutPrompt.lockEncryption(model: model) { _ in asked += 1; return .alertFirstButtonReturn }
        XCTAssertEqual(asked, 1); XCTAssertEqual(model.draft, "Secret plans", "Cancel keeps the text")
        NativeSignOutPrompt.lockEncryption(model: model) { _ in asked += 1; return .alertSecondButtonReturn }
        XCTAssertEqual(asked, 2); XCTAssertFalse(model.hasUnsentEncryptedText)
    }

    // MARK: Text and search

    func testPunctuationAfterAnAddressIsNotPartOfTheLink() {
        func links(_ text: String) -> [String] {
            ChatMessageFormatting.inlineFragments(in: text).compactMap { if case .bareLink(let range) = $0 { return (text as NSString).substring(with: range) }; return nil }
        }
        XCTAssertEqual(links("See https://example.com/a."), ["https://example.com/a"])
        XCTAssertEqual(links("(https://example.com/a), then https://example.com/b?x=1!"), ["https://example.com/a", "https://example.com/b?x=1"])
        XCTAssertEqual(links("https://example.com/wiki/Swift_(bird)"), ["https://example.com/wiki/Swift_(bird)"])
        XCTAssertEqual(links("https://example.com/a?b=c&d"), ["https://example.com/a?b=c&d"])
    }
    func testAStyleOverPartlyStyledTextLeavesNoStrayMarkers() {
        let text = "Plain *already* tail", edit = ChatComposerEdit.format(.bold, text: text, selection: NSRange(location: 0, length: text.utf16.count))
        XCTAssertEqual(edit.text, "*Plain* *already* *tail*")
        XCTAssertEqual(ChatComposerEdit.format(.bold, text: edit.text, selection: edit.selection).text, "Plain already tail")
    }
    func testSearchesIgnoreAccentsAndMeaninglessCharacters() {
        XCTAssertGreaterThan(ChatQuickSwitchMatch.score("José Núñez", "jose"), 0)
        XCTAssertGreaterThan(ChatQuickSwitchMatch.score("Jose", "josé"), 0)
        XCTAssertTrue(ChatReactionKind.matching(query: "::", category: nil, skinTone: 0).isEmpty)
        XCTAssertFalse(ChatReactionKind.matching(query: " ", category: nil, skinTone: 0).isEmpty)
    }
    func testAServerNameOnTheLocalNetworkIsAccepted() throws {
        XCTAssertEqual(try ChatAuthentication.serverURL("nas:5001").port, 5001)
        XCTAssertEqual(try ChatAuthentication.serverURL("https://nas").host, "nas")
        XCTAssertThrowsError(try ChatAuthentication.serverURL("nas"), "This can only be a QuickConnect ID")
    }

    // MARK: Files that another app writes after the drop

    private final class Promise: NSObject, NSFilePromiseProviderDelegate {
        let name: String, failure: Error?
        init(_ name: String, failure: Error? = nil) { self.name = name; self.failure = failure }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
            if failure == nil { try? Data(name.utf8).write(to: url) }
            completionHandler(failure)
        }
    }
    func testAPromisedFileDroppedOnAThreadIsAskedFor() {
        let drop = NativeConversationDropContainer(content: .init(EmptyView())), board = NSPasteboard.withUniqueName(), promise = Promise("Invoice.pdf")
        addTeardownBlock { board.releaseGlobally() }
        board.writeObjects([NSFilePromiseProvider(fileType: "com.adobe.pdf", delegate: promise)])
        var asked = 0
        drop.canReceive = { true }; drop.receive = { _ in XCTFail("Not a saved file"); return false }; drop.receivePromised = { _ in asked += 1; return true }
        XCTAssertTrue(Set(NativePromisedFiles.types).isSubset(of: Set(drop.host.registeredDraggedTypes)))
        let drag = SyntheticFileDraggingInfo(board)
        XCTAssertEqual(drop.draggingEntered(drag), .copy); XCTAssertTrue(drop.performDragOperation(drag)); XCTAssertEqual(asked, 1)
        drop.canReceive = { false }; XCTAssertFalse(drop.performDragOperation(drag)); XCTAssertEqual(asked, 1)
        withExtendedLifetime(promise) {}
    }
    func testOnlyItemsWithoutAFileOrPictureCountAsPromised() {
        let board = NSPasteboard.withUniqueName(); addTeardownBlock { board.releaseGlobally() }
        let promise = Promise("Invoice.pdf")
        board.writeObjects([NSFilePromiseProvider(fileType: "com.adobe.pdf", delegate: promise)])
        XCTAssertTrue(NativePromisedFiles.areOffered(by: board)); XCTAssertTrue(NativeComposerAttachmentReader.hasAttachment(board))
        board.clearContents()
        let saved = NSPasteboardItem(); saved.setString("file:///synthetic/a.pdf", forType: .fileURL)
        board.writeObjects([saved]); XCTAssertFalse(NativePromisedFiles.areOffered(by: board))
        withExtendedLifetime(promise) {}
    }
}
