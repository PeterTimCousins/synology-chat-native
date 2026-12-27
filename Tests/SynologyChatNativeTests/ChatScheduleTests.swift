import XCTest
import AppKit
import Combine
import SwiftUI
@testable import SynologyChatNative

@MainActor final class ChatScheduleTests:XCTestCase {
    private func client() async throws -> ChatAPIClient {
        let c = URLSessionConfiguration.ephemeral;c.protocolClasses = [ScheduleProtocol.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://schedule-fixture.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:c))
        try await api.discover();return api
    }
    private func draft(_ text:String = "Synthetic scheduled message 👋") -> ChatScheduleDraft { .init(message:text,date:Date(timeIntervalSinceNow:3600)) }
    private func job(_ id:Int64 = 28,message:String = "Synthetic scheduled message 👋") throws -> ChatScheduledMessage {
        try JSONDecoder().decode(ChatScheduledMessage.self,from:JSONSerialization.data(withJSONObject:["cronjob_id":id,"message":message,"send_at":Double(Int64(Date().timeIntervalSince1970*1000))+3600000]))
    }
    private func model(journal:ChatScheduledCreationJournal? = nil,host:String = "schedule-fixture.invalid") async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference:false,makeClient:{ session in
            let c = URLSessionConfiguration.ephemeral;c.protocolClasses = [ScheduleProtocol.self]
            return try ChatAPIClient(session:session,network:URLSession(configuration:c))
        },scheduleCreationJournal:journal)
        await model.connect(using:.init(session:.init(baseURL:URL(string:"https://\(host)")!,sid:"synthetic",synoToken:"synthetic"),username:"synthetic",importedFromOfficialApp:false))
        model.suspendLiveForProbe();model.liveStatus = .live;model.selection = 93
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    override func setUp() { super.setUp();ScheduleProtocol.reset() }
    override func tearDown() { ScheduleProtocol.observer = nil;ScheduleProtocol.held = nil;super.tearDown() }
    func testScheduleWireIsChannelScopedAndUsesMillisecondTimes() async throws {
        let api = try await client(),draft = try draft("  Synthetic scheduled message 👋  ").validated()
        var methods:[String] = []
        ScheduleProtocol.observer = { fields in
            guard fields["api"] == "SYNO.Chat.Post.Schedule" else { return };let method = fields["method"]!;methods.append(method);XCTAssertEqual(fields["version"],"1")
            if ["list","create"].contains(method) { XCTAssertEqual(fields["channel_id"],"93") }
            else { XCTAssertEqual(fields["cronjob_id"],"28");XCTAssertNil(fields["channel_id"]) }
            if ["create","set"].contains(method) { XCTAssertEqual(fields["send_at"],String(Int64(draft.milliseconds)));XCTAssertEqual(fields["message"],#""Synthetic scheduled message 👋""#) }
            XCTAssertNil(fields["thread_id"]);XCTAssertNil(fields["conn_id"])
        }
        let id = try await api.createScheduledMessage(channelID:93,draft:draft);XCTAssertEqual(id,28)
        _ = try await api.scheduledMessages(channelID:93);try await api.setScheduledMessage(id:id,draft:draft);try await api.cancelScheduledMessage(id:id)
        XCTAssertEqual(methods,["create","list","set","delete"])
        do { try await api.cancelScheduledMessage(id:0);XCTFail("Invalid ID sent") } catch ChatAPIError.invalidResponse { }
    }
    func testDraftValidationPreservesInternalWhitespaceAndRejectsPastAndUTF16Overflow() throws {
        let now = Date(timeIntervalSince1970:1000)
        let value = try ChatScheduleDraft(message:"  a\n  b  ",date:Date(timeIntervalSince1970:2000.125)).validated(now:now)
        XCTAssertEqual(value.message,"a\n  b");XCTAssertEqual(value.milliseconds,2000125)
        for text in [" \n ",String(repeating:"😀",count:1001)] { XCTAssertThrowsError(try ChatScheduleDraft(message:text,date:Date(timeIntervalSince1970:2000)).validated(now:now)) }
        XCTAssertNoThrow(try ChatScheduleDraft(message:String(repeating:"😀",count:1000),date:Date(timeIntervalSince1970:2000)).validated(now:now))
        for seconds in [999.0,1000.0,Double.infinity,Double.nan] { XCTAssertThrowsError(try ChatScheduleDraft(message:"x",date:Date(timeIntervalSince1970:seconds)).validated(now:now)) }
    }
    func testPendingListSortsAndRejectsDuplicateOrMalformedJobIdentities() async throws {
        let api = try await client();let first = try job(3),second = ChatScheduledMessage(cronjob_id:2,message:first.message,send_at:first.send_at)
        ScheduleProtocol.jobs = [first,second]
        let values = try await api.scheduledMessages(channelID:93)
        XCTAssertEqual(values.map(\.id),[2,3])
        ScheduleProtocol.jobs = [first,first]
        do { _ = try await api.scheduledMessages(channelID:93);XCTFail("Duplicate jobs accepted") } catch ChatAPIError.invalidResponse { }
        for object:[String:Any] in [["cronjob_id":0,"message":"x","send_at":1],["cronjob_id":2,"message":"","send_at":1],["cronjob_id":2,"message":"x","send_at":-1]] {
            let value = try JSONDecoder().decode(ChatScheduledMessage.self,from:JSONSerialization.data(withJSONObject:object));XCTAssertThrowsError(try value.validate())
        }
    }
    func testCanonicalCreateEditAndCancelRoundTripClearsOnlyScheduledDraft() async throws {
        let model = try await model(),original = draft();model.scheduleDrafts[93] = original;model.drafts[93] = "Ordinary draft"
        let created = try await model.saveScheduledMessage(channelID:93,draft:original)
        XCTAssertNil(model.scheduleDrafts[93]);XCTAssertEqual(model.drafts[93],"Ordinary draft")
        let edited = try await model.saveScheduledMessage(channelID:93,draft:draft("Edited synthetic schedule"),editing:created)
        XCTAssertEqual(edited.id,created.id);XCTAssertEqual(edited.message,"Edited synthetic schedule")
        let cancellation = try await model.cancelScheduledMessage(edited,channelID:93)
        XCTAssertEqual(cancellation, .cancelled)
        let pending = try await model.scheduledMessages(channelID:93);XCTAssertTrue(pending.isEmpty);XCTAssertFalse(model.scheduleBusy)
        XCTAssertEqual(ScheduleProtocol.writes,["create","set","delete"])
    }
    func testSuccessWithoutCanonicalCreationOrEditIsUncertainAndDraftIsRetained() async throws {
        let model = try await model(),value = draft();model.scheduleDrafts[93] = value;ScheduleProtocol.ignoreWrite = true
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:value);XCTFail("No-op create accepted") } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
        XCTAssertEqual(model.scheduleDrafts[93],value);XCTAssertEqual(ScheduleProtocol.writes,["create"])
        let existing = try job();ScheduleProtocol.jobs = [existing]
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:draft("Changed"),editing:existing);XCTFail("No-op edit accepted") } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
        XCTAssertEqual(ScheduleProtocol.writes,["create","set"])
    }
    func testLostSetReplyReadsExactResultWithoutRepeatingWrite() async throws {
        let model = try await model(), existing = try job()
        ScheduleProtocol.jobs = [existing]
        ScheduleProtocol.loseSetReply = true
        var methods: [String] = []
        ScheduleProtocol.observer = { fields in
            if fields["api"] == "SYNO.Chat.Post.Schedule", let method = fields["method"] { methods.append(method) }
        }
        let requested = draft("Updated café")
        let saved = try await model.saveScheduledMessage(channelID: 93, draft: requested, editing: existing)
        XCTAssertEqual(saved.id, existing.id)
        XCTAssertEqual(saved.send_at, requested.milliseconds)
        XCTAssertEqual(Data(saved.message.utf8), Data(requested.message.utf8))
        XCTAssertEqual(methods, ["list", "set", "list"])

        methods.removeAll()
        ScheduleProtocol.ignoreWrite = true
        do {
            _ = try await model.saveScheduledMessage(channelID: 93, draft: draft("Another update"), editing: saved)
            XCTFail("Unapplied edit was confirmed")
        } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
        XCTAssertEqual(methods, ["list", "set", "list", "list", "list"], "Looked again without repeating the write")
    }

    func testUnconfirmedEditSurvivesReopeningAndResolvesOnlyOnExactJobInItsConversation() async throws {
        let model = try await model()
        let original = try job(message: "Original")
        var proposed = draft("  café  ")
        proposed.date = ChatScheduleDraft.minutePrecision(proposed.date)
        ScheduleProtocol.jobs = [original]
        ScheduleProtocol.ignoreWrite = true
        do {
            _ = try await model.saveScheduledMessage(channelID: 93, draft: proposed, editing: original)
            XCTFail("Ignored edit confirmed")
        } catch let error as ChatScheduleFailure { XCTAssertTrue(error.uncertain) }
        let attempt = try XCTUnwrap(model.scheduledEditAttempts[93]?[original.id])
        XCTAssertEqual(attempt.draft, proposed)
        XCTAssertEqual(attempt.original, original)

        for jobs: [ChatScheduledMessage] in [
            [], [original],
            [.init(cronjob_id: original.id + 1, message: "café", send_at: proposed.milliseconds)],
            [.init(cronjob_id: original.id, message: "cafe\u{301}", send_at: proposed.milliseconds)],
            [.init(cronjob_id: original.id, message: "café", send_at: proposed.milliseconds + 1)]
        ] {
            ScheduleProtocol.jobs = jobs
            _ = try await model.scheduledMessages(channelID: 93)
            XCTAssertEqual(model.scheduledEditAttempts[93]?[original.id]?.id, attempt.id)
        }
        ScheduleProtocol.jobs = [attempt.requested]
        model.selection = 94
        _ = try await model.scheduledMessages(channelID: 94)
        XCTAssertEqual(model.scheduledEditAttempts[93]?[original.id]?.id, attempt.id)
        model.selection = 93
        _ = try await model.scheduledMessages(channelID: 93)
        XCTAssertNil(model.scheduledEditAttempts[93])
        XCTAssertEqual(ScheduleProtocol.writes, ["set"])
    }

    func testDiscardOnlyRemovesReviewedLocalEditAndSignOutClearsTheAccount() async throws {
        let model = try await model(), original = try job()
        ScheduleProtocol.jobs = [original]
        ScheduleProtocol.ignoreWrite = true
        func attempt(_ text: String) async throws -> ChatScheduledEditAttempt {
            do {
                _ = try await model.saveScheduledMessage(channelID: 93, draft: draft(text), editing: original)
                XCTFail("Ignored edit confirmed")
            } catch let error as ChatScheduleFailure { XCTAssertTrue(error.uncertain) }
            return try XCTUnwrap(model.scheduledEditAttempts[93]?[original.id])
        }
        let previous = try await attempt("First")
        let latest = try await attempt("Second")
        model.discardScheduledEdit(previous,channelID:93)
        model.discardScheduledEdit(latest,channelID:94)
        XCTAssertEqual(model.scheduledEditAttempts[93]?[original.id]?.id, latest.id)
        model.discardScheduledEdit(latest,channelID:93)
        XCTAssertTrue(model.scheduledEditAttempts.isEmpty)
        _ = try await attempt("Third")
        model.signOutLocally()
        XCTAssertTrue(model.scheduledEditAttempts.isEmpty)
        XCTAssertEqual(ScheduleProtocol.writes, ["set", "set", "set"])
        XCTAssertEqual(ScheduleProtocol.jobs, [original])
    }

    func testUnicodeRevisionInvalidatesEditAndCancelReview() async throws {
        let model = try await model(), reviewed = try job(message: "café")
        ScheduleProtocol.jobs = [.init(cronjob_id: reviewed.id, message: "cafe\u{301}", send_at: reviewed.send_at)]
        do {
            _ = try await model.saveScheduledMessage(channelID: 93, draft: draft("Changed"), editing: reviewed)
            XCTFail("Stale revision overwritten")
        } catch let failure as ChatScheduleFailure { XCTAssertFalse(failure.uncertain) }
        do {
            _ = try await model.cancelScheduledMessage(reviewed, channelID: 93)
            XCTFail("Stale revision cancelled")
        } catch let failure as ChatScheduleFailure { XCTAssertFalse(failure.uncertain) }
        XCTAssertTrue(ScheduleProtocol.writes.isEmpty)
    }

    func testConfirmationRequiresExactServerTextAndPreservesNewerDraftBytes() async throws {
        let model = try await model()
        var requested = draft("café")
        requested.sourceComposerText = requested.message
        var newer = requested
        newer.message = "cafe\u{301}"
        model.drafts[93] = newer.message
        model.scheduleDrafts[93] = newer
        let created = try await model.saveScheduledMessage(channelID: 93, draft: requested)
        XCTAssertEqual(model.drafts[93].map { Data($0.utf8) }, Data(newer.message.utf8))
        XCTAssertEqual(model.scheduleDrafts[93].map { Data($0.message.utf8) }, Data(newer.message.utf8))

        let replacement = newer.message
        ScheduleProtocol.observer = { fields in
            if fields["method"] == "set", let changed = ScheduleProtocol.jobs.first {
                ScheduleProtocol.jobs = [.init(cronjob_id: changed.id, message: replacement, send_at: changed.send_at)]
            }
        }
        do {
            _ = try await model.saveScheduledMessage(channelID: 93, draft: requested, editing: created)
            XCTFail("Confirmed different server text")
        } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
    }

    func testStaleOrNoLongerPendingJobsAreNotEditedOrCancelled() async throws {
        let model = try await model(),existing = try job();ScheduleProtocol.jobs = [try job(message:"Changed elsewhere")]
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:draft("Stale change"),editing:existing);XCTFail("Stale edit sent") } catch let failure as ChatScheduleFailure { XCTAssertFalse(failure.uncertain) }
        do { _ = try await model.cancelScheduledMessage(existing,channelID:93);XCTFail("Stale cancellation sent") } catch let failure as ChatScheduleFailure { XCTAssertFalse(failure.uncertain) }
        ScheduleProtocol.jobs = []
        do { _ = try await model.cancelScheduledMessage(existing,channelID:93);XCTFail("Delivered job cancelled") } catch let failure as ChatScheduleFailure { XCTAssertFalse(failure.uncertain) }
        XCTAssertTrue(ScheduleProtocol.writes.isEmpty)
    }
    func testScheduledLinkChecksExactPendingJobAndOnlyOpensRenderedDestinations() async throws {
        let model = try await model()
        let website = URL(string: "https://example.org/agenda")!
        let line = URL(string: "line://chat/group")!
        let existing = try job(message: "Hello @u:10 <https://example.org/agenda|Meeting agenda> line://chat/group \n`https://example.org/literal`")
        ScheduleProtocol.jobs = [existing]
        var opened: [URL] = []
        func follow(_ url: URL) async throws {
            try await model.openScheduledMessageLink(url, job: existing, channelID: 93, account: model.accountGeneration) {
                opened.append($0); return true
            }
        }
        try await follow(website)
        try await follow(line)
        do { try await follow(URL(string: "https://example.org/literal")!); XCTFail("Opened a URL in literal code") }
        catch ChatAPIError.invalidResponse { }
        let changed = ChatScheduledMessage(cronjob_id: existing.id, message: existing.message+" changed", send_at: existing.send_at)
        for pending in [[changed], []] {
            ScheduleProtocol.jobs = pending
            do { try await follow(website); XCTFail("Opened a link from a stale schedule") } catch is ChatTransferError { }
        }
        ScheduleProtocol.jobs = [existing]
        ScheduleProtocol.holdList = true
        let read = expectation(description: "Link validation in progress")
        ScheduleProtocol.observer = { if $0["api"] == "SYNO.Chat.Post.Schedule", $0["method"] == "list" { read.fulfill() } }
        let pending = Task { try await follow(website) }
        await fulfillment(of: [read], timeout: 2)
        model.selection = 94
        ScheduleProtocol.held?.finish(["success": true, "data": ["schedule_posts": [
            ["cronjob_id": existing.id, "message": existing.message, "send_at": existing.send_at] as [String: Any]
        ]]])
        do { try await pending.value; XCTFail("Opened after changing conversations") } catch is CancellationError { }
        XCTAssertEqual(opened, [website, line])
        XCTAssertTrue(ScheduleProtocol.writes.isEmpty)
    }

    func testScheduleFormattingResolvesUserMentionsAndKeepsBroadcastsPlain() {
        let value = ChatMessageFormatting.inline("@u:10 @channel @here #agenda", mentions: [10: "Peter"], hashtagLinks: false, highlightBroadcastMentions: false)
        XCTAssertEqual(String(value.characters), "@Peter @channel @here #agenda")
        XCTAssertNotNil(value[value.startIndex..<value.index(afterCharacter: value.startIndex)].backgroundColor)
        let broadcast = value.range(of: "@channel @here")!
        XCTAssertNil(value[broadcast].backgroundColor)
        XCTAssertTrue(NativeInlineLink.links(in: value).isEmpty)
    }

    func testLostCancellationReplyChecksThePendingListAndServerDeadlineWithoutReplaying() async throws {
        let model = try await model(), existing = try job()
        ScheduleProtocol.loseDeleteReply = true
        var calls: [String] = []
        ScheduleProtocol.observer = { fields in
            if fields["api"] == "SYNO.Chat.Post.Schedule" || fields["method"] == "ntp" {
                calls.append(fields["method"]!)
            }
        }
        for clock in [existing.send_at - 60000, existing.send_at + 60000, 0] {
            ScheduleProtocol.jobs = [existing]
            ScheduleProtocol.serverMilliseconds = clock
            calls.removeAll()
            let outcome = try await model.cancelScheduledMessage(existing, channelID: 93)
            let expected: ChatScheduleCancellationOutcome = clock == 0 ? .absentWithoutServerTime
                : (clock < existing.send_at ? .cancelled : .absentAfterDeadline)
            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(calls, ["list", "delete", "list", "ntp"])
            XCTAssertFalse(model.scheduleBusy)
        }
        ScheduleProtocol.jobs = [existing]
        ScheduleProtocol.ignoreWrite = true
        calls.removeAll()
        do {
            _ = try await model.cancelScheduledMessage(existing, channelID: 93)
            XCTFail("Still-pending job treated as cancelled")
        } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
        XCTAssertEqual(calls, ["list", "delete", "list"])
    }

    func testRejectedCancellationShowsTheServerErrorWithoutAnOutcomeRead() async throws {
        let model = try await model(), existing = try job()
        ScheduleProtocol.jobs = [existing]
        ScheduleProtocol.rejectDelete = true
        var calls: [String] = []
        ScheduleProtocol.observer = { fields in
            if fields["api"] == "SYNO.Chat.Post.Schedule" { calls.append(fields["method"]!) }
        }
        do {
            _ = try await model.cancelScheduledMessage(existing, channelID: 93)
            XCTFail("Server rejection accepted")
        } catch ChatAPIError.server(105) { }
        XCTAssertEqual(calls, ["list", "delete"])
        XCTAssertEqual(ScheduleProtocol.jobs, [existing])
    }

    func testIgnoredCancellationDoesNotClaimMessageWillNotSend() async throws {
        let model = try await model(),existing = try job();ScheduleProtocol.jobs = [existing];ScheduleProtocol.ignoreWrite = true
        do { _ = try await model.cancelScheduledMessage(existing,channelID:93);XCTFail("No-op cancellation accepted") } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
        XCTAssertEqual(ScheduleProtocol.writes,["delete"]);XCTAssertFalse(model.scheduleBusy)
    }
    func testSignOutAfterCreateDispatchRejectsOldAccountReadback() async throws {
        let model = try await model(),started = expectation(description:"Create held");ScheduleProtocol.holdCreate = true
        ScheduleProtocol.observer = { if $0["method"] == "create" { started.fulfill() } }
        let task = Task { try await model.saveScheduledMessage(channelID:93,draft:draft()) }
        await fulfillment(of:[started],timeout:2);model.signOutLocally();ScheduleProtocol.held?.finish(["success":true,"data":["cronjob_id":28]])
        do { _ = try await task.value;XCTFail("Old account result accepted") } catch is CancellationError { }
        XCTAssertFalse(model.scheduleBusy);XCTAssertTrue(model.scheduleDrafts.isEmpty)
    }
    func testSelectionChangeDuringPreflightPreventsDispatch() async throws {
        let model = try await model(),started = expectation(description:"List held");ScheduleProtocol.holdList = true
        ScheduleProtocol.observer = { if $0["api"] == "SYNO.Chat.Post.Schedule",$0["method"] == "list" { started.fulfill() } }
        let task = Task { try await model.saveScheduledMessage(channelID:93,draft:draft()) }
        await fulfillment(of:[started],timeout:2);model.selection = 94;ScheduleProtocol.held?.finish(["success":true,"data":["schedule_posts":[]]])
        do { _ = try await task.value;XCTFail("Wrong context dispatch") } catch is CancellationError { }
        XCTAssertTrue(ScheduleProtocol.writes.isEmpty);XCTAssertFalse(model.scheduleBusy)
    }
    func testEncryptedAndUnknownChannelsAreBlockedAndSignOutClearsDrafts() async throws {
        let model = try await model();model.scheduleDrafts[93] = draft();model.selection = 95
        XCTAssertFalse(model.canManageSchedules(channelID:95));XCTAssertFalse(model.canCreateSchedule)
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":95,"name":"Encrypted","type":"private","encrypted":true,"unread":0}"#.utf8))]
        XCTAssertFalse(model.canManageSchedules(channelID:95))
        do { _ = try await model.saveScheduledMessage(channelID:95,draft:draft());XCTFail("Encrypted scheduling sent") } catch { }
        XCTAssertTrue(ScheduleProtocol.writes.isEmpty);model.signOutLocally();XCTAssertTrue(model.scheduleDrafts.isEmpty)
    }
    func testConfirmedScheduleClearsItsSourceComposerButPreservesSubsequentTyping() async throws {
        let model = try await model()
        var value = draft();value.sourceComposerText = "Original ordinary draft";model.drafts[93] = value.sourceComposerText
        _ = try await model.saveScheduledMessage(channelID:93,draft:value)
        XCTAssertNil(model.drafts[93])
        model.drafts[93] = "New typing while scheduling"
        _ = try await model.saveScheduledMessage(channelID:93,draft:value)
        XCTAssertEqual(model.drafts[93],"New typing while scheduling")
    }
    private func recoveryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("schedule-recovery-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:directory) };return directory
    }
    func testLostCreateReplyBlocksReopenReconnectAndRecreatedModelUntilExplicitReviewedClear() async throws {
        let directory = try recoveryDirectory(),journal = ChatScheduledCreationJournal(directory:directory)
        let model = try await model(journal:journal),value = draft()
        ScheduleProtocol.loseCreateReply = true;model.scheduleDrafts[93] = value
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:value);XCTFail("Lost reply accepted") } catch let e as ChatScheduleFailure { XCTAssertTrue(e.uncertain) }
        XCTAssertEqual(ScheduleProtocol.jobs.count,1);XCTAssertEqual(ScheduleProtocol.writes,["create"])
        let receipt = try XCTUnwrap(model.pendingScheduledCreations[93]);XCTAssertNil(receipt.acknowledgedID)
        model.scheduleDrafts[93] = value // Represents sheet reopen; UI-local uncertainty is gone.
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:draft("Different reopened draft"));XCTFail("Duplicate create allowed") } catch { }
        let review = try await model.reviewScheduledCreation(channelID:93)
        XCTAssertEqual(review.matchingJobs.map(\.id),[28]);XCTAssertEqual(model.pendingScheduledCreations[93],receipt,"Reading or cancelling review must retain protection")
        model.signOutLocally()
        let restored = try await self.model(journal:ChatScheduledCreationJournal(directory:directory))
        XCTAssertEqual(restored.pendingScheduledCreations[93],receipt);XCTAssertFalse(restored.canCreateSchedule)
        do { _ = try await restored.saveScheduledMessage(channelID:93,draft:value);XCTFail("New model resent") } catch { }
        await restored.connect();restored.suspendLiveForProbe();restored.liveStatus = .live;restored.selection = 93
        XCTAssertEqual(restored.pendingScheduledCreations[93],receipt,"Reconnect must restore unresolved protection")
        let newReview = try await restored.reviewScheduledCreation(channelID:93)
        try await restored.clearReviewedScheduledCreation(newReview)
        XCTAssertNil(restored.pendingScheduledCreations[93]);XCTAssertTrue(restored.canCreateSchedule)
        XCTAssertEqual(ScheduleProtocol.writes,["create"],"Review/clear must perform no server write")
        await restored.connect();restored.suspendLiveForProbe();restored.liveStatus = .live;restored.selection = 93
        XCTAssertNil(restored.pendingScheduledCreations[93])
    }
    func testRecoveryExcludesExistingMatchingJobsAndAbsenceNeverUnlocks() async throws {
        let journal = ChatScheduledCreationJournal(directory:try recoveryDirectory()),model = try await model(journal:journal)
        let value = try draft().validated()
        ScheduleProtocol.jobs = [.init(cronjob_id:7,message:value.message,send_at:value.milliseconds),.init(cronjob_id:9,message:"Unrelated private job",send_at:value.milliseconds)]
        ScheduleProtocol.loseCreateReply = true
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:value) } catch { }
        let receipt = try XCTUnwrap(model.pendingScheduledCreations[93]);XCTAssertEqual(receipt.beforeMatchingJobIDs,[7])
        let review = try await model.reviewScheduledCreation(channelID:93);XCTAssertEqual(review.matchingJobs.map(\.id),[28])
        model.scheduleDrafts[93] = .init(message:value.message,date:Date(timeIntervalSince1970:1))
        ScheduleProtocol.jobs = [] // Delivery/removal is indistinguishable from an unsuccessful request.
        let absent = try await model.reviewScheduledCreation(channelID:93);XCTAssertTrue(absent.matchingJobs.isEmpty)
        XCTAssertEqual(model.pendingScheduledCreations[93],receipt);XCTAssertFalse(model.canCreateSchedule)
        do { try await model.clearReviewedScheduledCreation(review);XCTFail("Stale review cleared") } catch { }
        XCTAssertEqual(model.pendingScheduledCreations[93],receipt)
        try await model.clearReviewedScheduledCreation(absent)
        XCTAssertNil(model.pendingScheduledCreations[93]);XCTAssertEqual(ScheduleProtocol.writes,["create"])
    }
    func testLateAcknowledgementAfterAccountSwitchCheckpointsOriginalScopeOnly() async throws {
        let directory = try recoveryDirectory(),journal = ChatScheduledCreationJournal(directory:directory),model = try await model(journal:journal)
        let scope = try XCTUnwrap(journal.accountScope),started = expectation(description:"Create dispatched")
        ScheduleProtocol.holdCreate = true;ScheduleProtocol.observer = { if $0["method"] == "create" { started.fulfill() } }
        let task = Task { try await model.saveScheduledMessage(channelID:93,draft:draft()) }
        await fulfillment(of:[started],timeout:2);ScheduleProtocol.observer = nil
        let held = ScheduleProtocol.held;model.signOutLocally()
        let other = try await self.model(journal:ChatScheduledCreationJournal(directory:directory),host:"other-schedule-fixture.invalid")
        XCTAssertTrue(other.pendingScheduledCreations.isEmpty)
        held?.finish(["success":true,"data":["cronjob_id":28]])
        do { _ = try await task.value;XCTFail("Late result accepted in replacement account") } catch is CancellationError { }
        let old = try ChatScheduledCreationJournal(directory:directory).activate(scope:scope)
        XCTAssertEqual(old.count,1);XCTAssertEqual(old.first?.acknowledgedID,28)
        XCTAssertTrue(other.pendingScheduledCreations.isEmpty);XCTAssertEqual(ScheduleProtocol.writes,["create"])
    }
    func testDispatchedCancellationRetainsDurableReceipt() async throws {
        let directory = try recoveryDirectory(),journal = ChatScheduledCreationJournal(directory:directory),model = try await model(journal:journal)
        let started = expectation(description:"Create held"),scope = try XCTUnwrap(journal.accountScope)
        ScheduleProtocol.holdCreate = true;ScheduleProtocol.observer = { if $0["method"] == "create" { started.fulfill() } }
        let task = Task { try await model.saveScheduledMessage(channelID:93,draft:draft()) }
        await fulfillment(of:[started],timeout:2);ScheduleProtocol.observer = nil;task.cancel()
        ScheduleProtocol.held?.finish(["success":true,"data":["cronjob_id":28]])
        do { _ = try await task.value;XCTFail("Cancellation reported success") } catch { }
        XCTAssertFalse(model.canCreateSchedule)
        XCTAssertEqual(try ChatScheduledCreationJournal(directory:directory).activate(scope:scope).count,1)
        XCTAssertEqual(ScheduleProtocol.writes,["create"])
    }
    func testCorruptAndUnavailableJournalFailClosedBeforeCreate() async throws {
        for corrupt in [true,false] {
            let directory = try recoveryDirectory(),journal = ChatScheduledCreationJournal(directory:directory),model = try await model(journal:journal)
            let scope = try XCTUnwrap(journal.accountScope),file = directory.appendingPathComponent(scope+".json")
            if corrupt { try Data("invalid synthetic recovery".utf8).write(to:file) }
            else { try FileManager.default.removeItem(at:directory);try Data("not a directory".utf8).write(to:directory) }
            do { _ = try await model.saveScheduledMessage(channelID:93,draft:draft());XCTFail("Unsafe create dispatched") } catch { }
            XCTAssertNotNil(model.scheduleCreationRecoveryError);XCTAssertFalse(model.canCreateSchedule)
            XCTAssertTrue(ScheduleProtocol.writes.isEmpty)
        }
    }
    func testKnownCanonicalSuccessSurvivesCleanupFailureAndKeepsNewerDraft() async throws {
        let directory = try recoveryDirectory(),journal = ChatScheduledCreationJournal(directory:directory),model = try await model(journal:journal)
        let scope = try XCTUnwrap(journal.accountScope),file = directory.appendingPathComponent(scope+".json"),value = draft()
        model.scheduleDrafts[93] = value
        var listCount = 0
        ScheduleProtocol.observer = { fields in
            if fields["api"] == "SYNO.Chat.Post.Schedule",fields["method"] == "list" {
                listCount += 1
                if listCount == 2 {
                    model.scheduleDrafts[93] = self.draft("Newer schedule draft")
                    try? FileManager.default.removeItem(at:file);try? FileManager.default.createDirectory(at:file,withIntermediateDirectories:false)
                }
            }
        }
        let confirmed = try await model.saveScheduledMessage(channelID:93,draft:value)
        XCTAssertEqual(confirmed.id,28);XCTAssertNotNil(model.scheduleCreationRecoveryError)
        XCTAssertNotNil(model.pendingScheduledCreations[93]);XCTAssertEqual(model.scheduleDrafts[93]?.message,"Newer schedule draft")
        XCTAssertFalse(model.canCreateSchedule);XCTAssertEqual(ScheduleProtocol.writes,["create"])
    }
    func testCrossInstanceLeasePreventsConcurrentCreateAndClearWhileRequestRuns() async throws {
        let directory = try recoveryDirectory(),first = try await model(journal:ChatScheduledCreationJournal(directory:directory)),second = try await model(journal:ChatScheduledCreationJournal(directory:directory))
        let started = expectation(description:"First create held");ScheduleProtocol.holdCreate = true
        ScheduleProtocol.observer = { if $0["method"] == "create" { started.fulfill() } }
        let task = Task { try await first.saveScheduledMessage(channelID:93,draft:draft()) }
        await fulfillment(of:[started],timeout:2);ScheduleProtocol.observer = nil
        do { _ = try await second.saveScheduledMessage(channelID:93,draft:draft("Another schedule"));XCTFail("Concurrent create") } catch { }
        do { _ = try await second.reviewScheduledCreation(channelID:93);XCTFail("Read review crossed live operation") } catch { }
        ScheduleProtocol.held?.finish(["success":true,"data":["cronjob_id":28]])
        _ = try await task.value
        XCTAssertEqual(ScheduleProtocol.writes,["create"])
        let pending = try await second.scheduledMessages(channelID:93);XCTAssertEqual(pending.count,1)
        XCTAssertNil(second.pendingScheduledCreations[93]);XCTAssertTrue(second.canCreateSchedule)
    }
    func testPreflightContextChangeLeavesNoPersistentCreationReceipt() async throws {
        let journal = ChatScheduledCreationJournal(directory:try recoveryDirectory()),model = try await model(journal:journal),scope = try XCTUnwrap(journal.accountScope)
        let started = expectation(description:"Preflight held");ScheduleProtocol.holdList = true
        ScheduleProtocol.observer = { if $0["api"] == "SYNO.Chat.Post.Schedule",$0["method"] == "list" { started.fulfill() } }
        let task = Task { try await model.saveScheduledMessage(channelID:93,draft:draft()) }
        await fulfillment(of:[started],timeout:2);ScheduleProtocol.observer = nil;model.selection = 94
        ScheduleProtocol.held?.finish(["success":true,"data":["schedule_posts":[]]])
        do { _ = try await task.value;XCTFail("Selection-change create") } catch is CancellationError { }
        XCTAssertTrue(try journal.activate(scope:scope).isEmpty);XCTAssertTrue(ScheduleProtocol.writes.isEmpty)
    }
    func testCancellationAfterReceiptPublicationBeforeDispatchRemovesOnlyUnsentProtection() async throws {
        let journal = ChatScheduledCreationJournal(directory:try recoveryDirectory()),model = try await model(journal:journal),scope = try XCTUnwrap(journal.accountScope)
        var operation:Task<ChatScheduledMessage,Error>?
        let observation = model.$pendingScheduledCreations.sink { records in
            if records[93] != nil { operation?.cancel() }
        }
        defer { observation.cancel() }
        let task = Task { try await model.saveScheduledMessage(channelID:93,draft:draft()) };operation = task
        do { _ = try await task.value;XCTFail("Cancelled undispatched creation succeeded") } catch is CancellationError { }
        XCTAssertTrue(ScheduleProtocol.writes.isEmpty)
        XCTAssertNil(model.pendingScheduledCreations[93]);XCTAssertTrue(try journal.activate(scope:scope).isEmpty)
        XCTAssertFalse(model.scheduleBusy);XCTAssertTrue(model.canCreateSchedule)
    }
    func testOldReviewedOperationCannotClearAReplacementAttempt() async throws {
        let model = try await model(journal:ChatScheduledCreationJournal(directory:try recoveryDirectory()))
        ScheduleProtocol.loseCreateReply = true
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:draft()) } catch { }
        let oldReview = try await model.reviewScheduledCreation(channelID:93)
        try await model.clearReviewedScheduledCreation(oldReview)
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:draft("Replacement synthetic attempt")) } catch { }
        let replacement = try XCTUnwrap(model.pendingScheduledCreations[93]);XCTAssertNotEqual(replacement.operationID,oldReview.record.operationID)
        do { try await model.clearReviewedScheduledCreation(oldReview);XCTFail("Old operation review cleared replacement") } catch { }
        XCTAssertEqual(model.pendingScheduledCreations[93],replacement);XCTAssertEqual(ScheduleProtocol.writes,["create","create"])
    }
    func testHiddenRecoverySurfacesRetainProtectionAndDraftWithoutServerWrites() async throws {
        let model = try await model(journal:ChatScheduledCreationJournal(directory:try recoveryDirectory())),value = draft()
        model.scheduleDrafts[93] = value;model.drafts[93] = "Synthetic ordinary draft retained"
        ScheduleProtocol.loseCreateReply = true
        do { _ = try await model.saveScheduledMessage(channelID:93,draft:value) } catch { }
        let receipt = try XCTUnwrap(model.pendingScheduledCreations[93]),review = try await model.reviewScheduledCreation(channelID:93)
        XCTAssertEqual(review.matchingJobs.count,1)
        let surfaces:[(String,AnyView,NSSize)] = [
            ("composer",AnyView(NativeScheduleComposer(model:model,channelID:93)),NSSize(width:700,height:570)),
            ("pending-list",AnyView(NativeScheduledMessagesView(model:model,channelID:93)),NSSize(width:720,height:600)),
            ("review",AnyView(NativeScheduledCreationRecoveryView.fixture(model:model,channelID:93,review:review)),NSSize(width:680,height:540))]
        for (name,view,size) in surfaces {
            let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:.borderless,backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView:view.preferredColorScheme(.dark));window.contentView = host
            defer { window.contentView = nil;window.close() }
            host.frame = NSRect(origin:.zero,size:size);host.layoutSubtreeIfNeeded();host.displayIfNeeded()
            try await Task.sleep(nanoseconds:40_000_000)
            host.layoutSubtreeIfNeeded();host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds));host.cacheDisplay(in:host.bounds,to:bitmap)
            let png = try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
            XCTAssertFalse(window.isVisible);XCTAssertGreaterThan(png.count,1000)
            XCTAssertEqual(host.bounds.size,size)
            if let folder = ProcessInfo.processInfo.environment["NATIVE_SCHEDULE_RECOVERY_RENDER_DIR"] {
                let output = URL(fileURLWithPath:folder,isDirectory:true)
                try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
                let file = output.appendingPathComponent(name+".png")
                XCTAssertFalse(FileManager.default.fileExists(atPath:file.path));try png.write(to:file,options:.withoutOverwriting)
            }
        }
        XCTAssertEqual(model.pendingScheduledCreations[93],receipt);XCTAssertEqual(model.scheduleDrafts[93],value)
        XCTAssertEqual(model.drafts[93],"Synthetic ordinary draft retained");XCTAssertEqual(ScheduleProtocol.writes,["create"])
    }
    func testIndependentScheduleCreationPreservesMatchingRetainedAndOrdinaryDrafts() async throws {
        let model = try await model()
        var value = draft("Independent :smile:")
        value.sourceComposerText = value.message
        model.draft = value.message
        model.retainScheduleDraft(value, channelID: 93, entry: .messageDraft)
        model.retainScheduleDraft(value, channelID: 93, entry: .independent)
        let saved = try await model.saveScheduledMessage(channelID: 93, draft: value, entry: .independent)
        XCTAssertEqual(saved.message, "Independent :smile:")
        XCTAssertEqual(ScheduleProtocol.writes, ["create"])
        XCTAssertNil(model.retainedScheduleDraft(channelID: 93, entry: .independent))
        XCTAssertEqual(model.retainedScheduleDraft(channelID: 93, entry: .messageDraft), value)
        XCTAssertEqual(model.draft, value.message)
        model.retainScheduleDraft(value, channelID: 93, entry: .independent)
        model.signOutLocally()
        XCTAssertNil(model.retainedScheduleDraft(channelID: 93, entry: .independent))
        XCTAssertNil(model.retainedScheduleDraft(channelID: 93, entry: .messageDraft))
    }

    func testIndependentScheduleEditorSubmitsTypedEmojiAndKeepsTheMainDraft() async throws {
        let model = try await model()
        model.draft = "Unsent main message"
        let owner = UUID()
        model.beginMessageEditing(owner: owner)
        defer { model.endMessageEditing(owner: owner) }
        let host = NSHostingView(rootView: NativeScheduleComposer(model: model, channelID: 93))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 700, height: 570),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func settle() async throws {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        func find(_ view: NSView) -> NativeComposerText.ComposerTextView? {
            if let editor = view as? NativeComposerText.ComposerTextView { return editor }
            return view.subviews.lazy.compactMap(find).first
        }
        try await settle()
        let editor = try XCTUnwrap(find(host))
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await settle()
        editor.insertText("Scheduled :smile", replacementRange: editor.selectedRange())
        try await settle()
        editor.insertText(":", replacementRange: editor.selectedRange())
        try await settle()
        XCTAssertEqual(editor.string, "Scheduled " + ChatReactionKind.smile.emoji)
        XCTAssertEqual(model.retainedScheduleDraft(channelID: 93, entry: .independent)?.message, "Scheduled :smile:")
        let save = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(host.performKeyEquivalent(with: save))
        for _ in 0..<40 where ScheduleProtocol.jobs.isEmpty || model.scheduleBusy { try await settle() }
        XCTAssertEqual(ScheduleProtocol.writes, ["create"])
        XCTAssertEqual(ScheduleProtocol.jobs.map(\.message), ["Scheduled :smile:"])
        XCTAssertNil(model.retainedScheduleDraft(channelID: 93, entry: .independent))
        XCTAssertEqual(model.draft, "Unsent main message")
    }

    func testQuickTimeResolvesFromSubmissionAndCustomDateIsRetained() throws {
        let submitted = Date(timeIntervalSince1970: 1_800_000_000.125)
        let oldDate = submitted.addingTimeInterval(-86400)
        var draft = ChatScheduleDraft(message: "  Later  ", date: oldDate)
        XCTAssertEqual(ChatScheduleDelay.allCases.map(\.rawValue), [10, 20, 60, 120, 240, 480, 1440])
        for delay in ChatScheduleDelay.allCases {
            draft.delay = delay
            let fixed = try draft.validated(now: submitted)
            XCTAssertNil(fixed.delay)
            XCTAssertEqual(fixed.milliseconds, 1_800_000_000_125 + Double(delay.rawValue * 60_000))
            XCTAssertEqual(fixed.message, "Later")
            XCTAssertEqual(try fixed.validated(now: submitted.addingTimeInterval(42)), fixed)
            XCTAssertEqual(draft.date, oldDate)
        }
        draft.delay = nil
        XCTAssertThrowsError(try draft.validated(now: submitted))
    }

    func testRelativeCreationUsesNASClockAndJournalsTheExactWireTimeOnLostReply() async throws {
        let model = try await model(journal: ChatScheduledCreationJournal(directory: try recoveryDirectory()))
        var value = draft()
        value.date = .distantPast
        value.delay = .tenMinutes
        model.retainScheduleDraft(value, channelID: 93, entry: .independent)
        ScheduleProtocol.serverMilliseconds = (Date().timeIntervalSince1970 - 86400) * 1000
        ScheduleProtocol.loseCreateReply = true
        do {
            try await model.saveScheduledMessage(channelID: 93, draft: value, entry: .independent)
            XCTFail("Expected a lost acknowledgement")
        } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
        let job = try XCTUnwrap(ScheduleProtocol.jobs.first)
        XCTAssertEqual(job.send_at, ScheduleProtocol.serverMilliseconds + 600000, accuracy: 3000)
        let review = try await model.reviewScheduledCreation(channelID: 93)
        XCTAssertEqual(Double(review.record.sendAt), job.send_at)
        XCTAssertEqual(review.matchingJobs, [job])
        XCTAssertEqual(model.retainedScheduleDraft(channelID: 93, entry: .independent), value)
        XCTAssertEqual(ScheduleProtocol.writes, ["create"])
    }

    func testPendingRelativeJobRemainsEditableAndCancellableWhenTheNASClockIsBehind() async throws {
        let model = try await model(journal: ChatScheduledCreationJournal(directory: try recoveryDirectory()))
        ScheduleProtocol.serverMilliseconds = (Date().timeIntervalSince1970 - 86400) * 1000
        let value = ChatScheduleDraft(message: "Relative job", delay: .tenMinutes)
        let scheduled = try await model.saveScheduledMessage(channelID: 93, draft: value)
        XCTAssertLessThan(scheduled.date, Date())
        XCTAssertGreaterThan(scheduled.date, model.scheduleNow)
        let edited = try await model.saveScheduledMessage(channelID: 93, draft: .init(message: "Fixed edit", date: scheduled.date), editing: scheduled)
        XCTAssertEqual(edited.send_at, scheduled.send_at)
        let cancelled = try await model.cancelScheduledMessage(edited, channelID: 93)
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertEqual(ScheduleProtocol.writes, ["create", "set", "delete"])
        model.signOutLocally()
        XCTAssertEqual(model.scheduleNow.timeIntervalSinceNow, 0, accuracy: 2)
    }

    func testRelativeDeadlineDoesNotSlideDuringPreparation() async throws {
        let model = try await model(journal: ChatScheduledCreationJournal(directory: try recoveryDirectory()))
        var value = draft()
        value.delay = .tenMinutes
        let now = Date()
        ScheduleProtocol.serverMilliseconds = now.timeIntervalSince1970 * 1000 + 3600000
        let confirmed = try await model.saveScheduledMessage(channelID: 93, draft: value, submittedAt: now.addingTimeInterval(-120))
        XCTAssertEqual(confirmed.send_at, ScheduleProtocol.serverMilliseconds + 480000, accuracy: 3000)
        do {
            try await model.saveScheduledMessage(channelID: 93, draft: value, submittedAt: now.addingTimeInterval(-601))
            XCTFail("Extended a deadline that expired during preparation")
        } catch let failure as ChatScheduleFailure { XCTAssertFalse(failure.uncertain) }
        XCTAssertEqual(ScheduleProtocol.writes, ["create"])
        XCTAssertNil(model.pendingScheduledCreations[93])
    }

    func testRelativeEditKeepsItsAttemptedTimeAndClockFailureNeverDispatches() async throws {
        let model = try await model(), job = try job()
        ScheduleProtocol.jobs = [job]
        var value = draft("  Relative edit  ")
        value.delay = .twentyMinutes
        do {
            try await model.saveScheduledMessage(channelID: 93, draft: value, editing: job)
            XCTFail("Used a fallback time after NAS time failed")
        } catch ChatAPIError.invalidResponse { }
        XCTAssertTrue(ScheduleProtocol.writes.isEmpty)
        XCTAssertNil(model.scheduledEditAttempts[93])

        ScheduleProtocol.serverMilliseconds = (Date().timeIntervalSince1970 - 3600) * 1000
        ScheduleProtocol.ignoreWrite = true
        do {
            try await model.saveScheduledMessage(channelID: 93, draft: value, editing: job)
            XCTFail("Unapplied change treated as confirmed")
        } catch let failure as ChatScheduleFailure { XCTAssertTrue(failure.uncertain) }
        let receipt = try XCTUnwrap(model.scheduledEditAttempts[93]?[job.id])
        XCTAssertNil(receipt.draft.delay)
        XCTAssertEqual(receipt.draft.message, value.message)
        XCTAssertEqual(receipt.draft.milliseconds, receipt.requested.send_at)
        XCTAssertEqual(receipt.requested.send_at, ScheduleProtocol.serverMilliseconds + 1200000, accuracy: 3000)
        XCTAssertEqual(ScheduleProtocol.writes, ["set"])
    }

    func testNewScheduleDefaultsToLocalNoonTomorrowAcrossClockChangesAndNewYear() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        for (year, month, day, nextYear, nextMonth, nextDay) in [
            (2026, 3, 28, 2026, 3, 29), (2026, 10, 24, 2026, 10, 25), (2026, 12, 31, 2027, 1, 1)
        ] {
            for hour in [0, 9, 23] {
                let now = try XCTUnwrap(calendar.date(from: .init(year: year, month: month, day: day, hour: hour, minute: 56)))
                let expected = try XCTUnwrap(calendar.date(from: .init(year: nextYear, month: nextMonth, day: nextDay, hour: 12)))
                XCTAssertEqual(ChatScheduleDraft.defaultDate(now: now, calendar: calendar), expected)
            }
        }
    }
    func testMinutePickerDropsInvisibleSecondsWhileAPIDraftPreservesExactTimestamp() throws {
        let exact = Date(timeIntervalSince1970:2000.125)
        XCTAssertEqual(ChatScheduleDraft.minutePrecision(exact).timeIntervalSince1970,1980)
        XCTAssertEqual(ChatScheduleDraft(message:"API",date:exact).milliseconds,2000125)
        let initial = ChatScheduleDraft();XCTAssertEqual(initial.date.timeIntervalSince1970.truncatingRemainder(dividingBy:60),0);XCTAssertGreaterThan(initial.date,Date())
    }
}

private final class ScheduleProtocol:URLProtocol {
    static var jobs:[ChatScheduledMessage] = []
    static var writes:[String] = []
    static var ignoreWrite = false
    static var loseDeleteReply = false
    static var rejectDelete = false
    static var serverMilliseconds: Double = 0
    static var loseSetReply = false
    static var loseCreateReply = false
    static var holdCreate = false
    static var holdList = false
    static var held:ScheduleProtocol?
    static var observer:(([String:String])->Void)?
    static var nextID:Int64 = 28
    static var createdID:Int64 = 28
    static func reset() { jobs = [];writes = [];ignoreWrite = false;loseDeleteReply = false;rejectDelete = false;serverMilliseconds = 0;loseCreateReply = false;loseSetReply = false;holdCreate = false;holdList = false;held = nil;observer = nil;nextID = 28;createdID = 28 }
    override class func canInit(with request:URLRequest)->Bool { true }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty,let stream = request.httpBodyStream { stream.open();defer { stream.close() };var b = [UInt8](repeating:0,count:4096);while stream.hasBytesAvailable { let n = stream.read(&b,maxLength:b.count);if n <= 0 { break };bytes.append(contentsOf:b.prefix(n)) } }
        var query = URLComponents();query.percentEncodedQuery = String(decoding:bytes,as:UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last });let api = request.url!.lastPathComponent,method = fields["method"] ?? ""
        if request.url!.path.contains("SYNO.API.Info") { finish(["success":true,"data":Dictionary(uniqueKeysWithValues:["SYNO.Chat.Post.Schedule","SYNO.Chat.Post","SYNO.Chat.User","SYNO.Chat.Channel","SYNO.Chat.Misc","SYNO.Chat.Admin.Setting"].map { ($0,["path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"] as [String:Any]) })]);return }
        if api == "SYNO.Chat.Post.Schedule" {
            if method != "list" { Self.writes.append(method) }
            if method == "create" { Self.createdID = Self.nextID;Self.nextID += 1 }
            if ["create","set"].contains(method),!Self.ignoreWrite {
                let message = (try? JSONDecoder().decode(String.self,from:Data((fields["message"] ?? "").utf8))) ?? ""
                let time = Double(fields["send_at"] ?? "0") ?? 0,id = method == "create" ? Self.createdID : Int64(fields["cronjob_id"] ?? "28") ?? 28
                Self.jobs.removeAll { $0.id == id };Self.jobs.append(.init(cronjob_id:id,message:message,send_at:time))
            }
            if method == "delete", Self.rejectDelete {
                Self.observer?(fields)
                finish(["success": false, "error": ["code": 105]])
                return
            }
            if method == "delete",!Self.ignoreWrite { Self.jobs.removeAll { $0.id == Int64(fields["cronjob_id"] ?? "") } }
            if method == "create",Self.loseCreateReply { client?.urlProtocol(self,didFailWithError:URLError(.networkConnectionLost));return }
            if method == "create",Self.holdCreate { Self.held = self;Self.observer?(fields);return }
            if method == "list",Self.holdList { Self.held = self;Self.observer?(fields);return }
        }
        Self.observer?(fields)
        if api == "SYNO.Chat.Post.Schedule",
           (method == "set" && Self.loseSetReply || method == "delete" && Self.loseDeleteReply) {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        switch (api,method) {
        case ("SYNO.Chat.Post.Schedule","list"):finish(["success":true,"data":["schedule_posts":Self.jobs.map { ["cronjob_id":$0.id,"message":$0.message,"send_at":$0.send_at] as [String:Any] }]])
        case ("SYNO.Chat.Post.Schedule","create"):finish(["success":true,"data":["cronjob_id":Self.createdID]])
        case ("SYNO.Chat.Post.Schedule",_):finish(["success":true])
        case ("SYNO.Chat.User","list"):finish(["success":true,"data":["users":[["user_id":10,"username":"synthetic","nickname":"Peter","type":"human","human_type":"dsm"]]]])
        case ("SYNO.Chat.Channel","list"):finish(["success":true,"data":["channels":[93,94].map { ["channel_id":$0,"name":"Synthetic \($0)","type":"public","encrypted":false,"unread":0] as [String:Any] }]])
        case ("SYNO.Chat.Misc","ntp"):finish(["success": true, "data": ["time": Self.serverMilliseconds]])
        case ("SYNO.Chat.Misc",_):finish(["success":true,"data":["acls":[]]])
        case ("SYNO.Chat.Admin.Setting",_):finish(["success":true,"data":["hide_post_url_preview":true,"file_size_limit":0]])
        case ("SYNO.Chat.Post","list"):finish(["success":true,"data":["posts":[]]])
        default:finish(["success":false,"error":["code":400]])
        }
    }
    func finish(_ object:[String:Any]) { let bytes = try! JSONSerialization.data(withJSONObject:object);client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:bytes);client?.urlProtocolDidFinishLoading(self) }
    override func stopLoading() { }
}
