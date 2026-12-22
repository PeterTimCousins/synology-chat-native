import XCTest
@testable import SynologyChatNative

@MainActor final class ChatPollTests:XCTestCase {
    private func json(_ value:Any) throws -> Data { try JSONSerialization.data(withJSONObject:value) }
    private func fixture() throws -> [String:Any] { try JSONSerialization.jsonObject(with:Data(contentsOf:XCTUnwrap(Bundle.module.url(forResource:"ChatPoll",withExtension:"json",subdirectory:"Fixtures")))) as! [String:Any] }
    private func post() throws -> ChatPost { try JSONDecoder().decode(ChatPost.self,from:json(PollProtocol.post)) }
    private func client() async throws -> ChatAPIClient {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [PollProtocol.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://poll-fixture.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:config));try await api.discover();return api
    }
    private func model() async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference:false,makeClient:{ session in
            let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [PollProtocol.self];return try ChatAPIClient(session:session,network:URLSession(configuration:config))
        })
        await model.connect(using:.init(session:.init(baseURL:URL(string:"https://poll-fixture.invalid")!,sid:"synthetic",synoToken:"synthetic"),username:"synthetic",importedFromOfficialApp:false))
        model.suspendLiveForProbe();model.liveStatus = .live;model.selection = 93;model.posts = [try post()]
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    override func setUpWithError() throws { PollProtocol.post = try fixture();PollProtocol.serverTime = 0;PollProtocol.observer = nil;PollProtocol.hold = false;PollProtocol.held = nil;PollProtocol.errorOnWrite = false;PollProtocol.ignoreWrites = false;PollProtocol.onDelete = nil;PollProtocol.onList = nil;PollProtocol.afterOwnerWrite = nil }
    override func tearDown() { PollProtocol.observer = nil;PollProtocol.hold = false;PollProtocol.held = nil;super.tearDown() }
    private func notice(_ fields: [String: Any]) throws -> ChatPost {
        var value = try fixture()
        value["type"] = "system"
        value["post_id"] = 999
        value["props"] = nil
        value["system_props"] = fields
        return try JSONDecoder().decode(ChatPost.self, from: json(value))
    }

    func testPollNoticeOnlyResolvesSameChannelPollEventsAndValidThreadIDs() throws {
        let base: [String: Any] = ["event":"post.vote.update", "post_id":123, "channel_id":93]
        XCTAssertEqual(try notice(base).noticeReference, .init(kind:.poll, channelID:93, postID:123, threadID:nil))
        func replacing(_ key: String, _ value: Any) throws -> ChatNoticeReference? {
            var fields = base
            fields[key] = value
            return try notice(fields).noticeReference
        }
        XCTAssertEqual(try replacing("event", "post.vote.close")?.postID, 123)
        XCTAssertEqual(try replacing("thread_id", 12)?.threadID, 12)
        XCTAssertEqual(try replacing("event", "post.pin")?.kind, .pin)
        XCTAssertNil(try replacing("event", "post.unpin"))
        XCTAssertNil(try replacing("thread_id", -1))
        XCTAssertNil(try replacing("channel_id", 94))
        XCTAssertNil(try replacing("post_id", 999))
        XCTAssertNil(try replacing("post_id", "123"))
    }

    func testThreadNoticeRejectsMismatchedRootsAndUsesReplyAuthor() throws {
        let root = try notice(["event":"thread.create","post_id":100,"thread_id":100])
        XCTAssertEqual(root.noticeReference, .init(kind:.thread, channelID:93, postID:100, threadID:nil))
        XCTAssertNil(try notice(["event":"thread.create","post_id":100,"thread_id":42]).noticeReference)
        XCTAssertNil(try notice(["event":"comment.create","post_id":100,"thread_id":100]).noticeReference)
        let activity = try notice(["event":"comment.create","post_id":101,"thread_id":100,"trigger_user_id":10])
        XCTAssertEqual(activity.noticeReference, .init(kind:.reply, channelID:93, postID:101, threadID:100))
        XCTAssertEqual(activity.systemEventText(names:[10:"Sender",11:"Reply author"],replyAuthorID:11), "Reply author replied in a thread.")
        XCTAssertEqual(activity.systemEventText(names:[10:"Sender"]), "A member replied in a thread.")
        XCTAssertEqual(root.systemEventText(names:[:]), "A member started a thread.")
    }

    func testReplyNoticeWithoutThreadHintResolvesOnlyAnActualReply() async throws {
        let model = try await model(), source = try post()
        let activity = try notice(["event":"comment.create","post_id":source.id])
        let reference = try XCTUnwrap(activity.noticeReference)
        model.posts = [activity]
        let rejected = try await model.resolveNotice(activity, reference:reference)
        XCTAssertNil(rejected)
        PollProtocol.post["thread_id"] = 450
        let reply = try await model.resolveNotice(activity, reference:reference)
        XCTAssertEqual(reply?.thread_id,450)
        model.replies = [try XCTUnwrap(reply)]
        var reads = 0
        PollProtocol.observer = { _,_ in reads += 1 }
        let cached = try await model.resolveNotice(activity, reference:reference)
        XCTAssertEqual(cached?.id, source.id)
        XCTAssertEqual(reads,0)
    }

    func testPollNoticeResolvesMissingReplyExactlyWithoutMovingReaderOrMutating() async throws {
        PollProtocol.post["thread_id"] = 900
        let model = try await model(), source = try post()
        let notice = try notice(["event":"post.vote.close","post_id":source.id,"thread_id":900])
        let reference = try XCTUnwrap(notice.noticeReference)
        model.posts = [notice]
        model.draft = "Keep this draft"
        var calls: [[String:String]] = []
        PollProtocol.observer = { _, fields in calls.append(fields) }
        let fetched = try await model.resolveNotice(notice, reference: reference)
        XCTAssertEqual(fetched?.id, source.id)
        XCTAssertEqual(calls.map { $0["method"] }, ["list"])
        XCTAssertEqual(calls.first?["thread_id"], "900")
        XCTAssertEqual(calls.first?["prev_count"], "0")
        XCTAssertEqual(calls.first?["next_count"], "0")
        XCTAssertEqual(model.posts.map(\.id), [notice.id])
        XCTAssertEqual(model.draft, "Keep this draft")
        model.replies = [source]
        let loaded = try await model.resolveNotice(notice, reference: reference)
        XCTAssertEqual(loaded?.id, source.id)
        XCTAssertEqual(calls.count, 1)
        model.replies = []
        PollProtocol.onList = { $0.finish(["success":true,"data":["posts":[]]]) }
        let missing = try await model.resolveNotice(notice, reference: reference)
        XCTAssertNil(missing)
    }

    func testPinNoticeRechecksPinAndOpensItsThreadWithoutReplacingHistory() async throws {
        PollProtocol.post["type"] = "file"
        PollProtocol.post["props"] = nil
        let model = try await model(), source = try post()
        let notice = try notice(["event":"post.pin","post_id":source.id])
        let reference = try XCTUnwrap(notice.noticeReference)
        model.posts = [notice]
        model.draft = "unfinished message"
        let fetched = try await model.resolveNotice(notice, reference: reference)
        XCTAssertEqual(fetched?.type, "file")
        do {
            try await model.openNoticeSource(source, notice:notice, reference:reference, account:model.accountGeneration)
            XCTFail("Opened an unpinned source")
        } catch let error as ChatTransferError {
            XCTAssertEqual(error.message, "This message is no longer pinned.")
        }
        XCTAssertNil(model.threadRoot)
        PollProtocol.post["last_pin_at"] = 1000
        try await model.openNoticeSource(source, notice:notice, reference:reference, account:model.accountGeneration)
        XCTAssertEqual(model.threadRoot?.id, source.id)
        XCTAssertEqual(model.posts.map(\.id), [notice.id])
        XCTAssertEqual(model.draft, "unfinished message")
    }

    func testPinnedThreadFinishesItsReplyReadWhenOriginatingNoticeDisappears() async throws {
        PollProtocol.post["type"] = "normal"
        PollProtocol.post["last_pin_at"] = 1000
        let model = try await model(), source = try post()
        let notice = try notice(["event":"post.pin","post_id":source.id])
        let reference = try XCTUnwrap(notice.noticeReference)
        model.posts = [notice]
        let readingReplies = expectation(description:"New thread started reading its replies")
        var pending: PollProtocol?
        var requestedRoot = false
        PollProtocol.onList = { request in
            if requestedRoot {
                pending = request
                readingReplies.fulfill()
            } else {
                requestedRoot = true
                request.finish(["success":true,"data":["posts":[PollProtocol.post]]])
            }
        }
        let click = Task { try await model.openNoticeSource(source, notice:notice, reference:reference, account:model.accountGeneration) }
        await fulfillment(of:[readingReplies],timeout:3)
        click.cancel()
        var reply = PollProtocol.post
        reply["post_id"] = source.id+1
        reply["thread_id"] = source.id
        try XCTUnwrap(pending).finish(["success":true,"data":["posts":[reply]]])
        try await click.value
        XCTAssertEqual(model.threadRoot?.id, source.id)
        XCTAssertEqual(model.replies.map(\.id), [source.id+1])
    }

    func testPinLookupCannotOpenAThreadAfterTheNoticeIsRemoved() async throws {
        PollProtocol.post["type"] = "normal"
        PollProtocol.post["last_pin_at"] = 1000
        let model = try await model(), source = try post()
        let notice = try notice(["event":"post.pin","post_id":source.id])
        let reference = try XCTUnwrap(notice.noticeReference)
        model.posts = [notice]
        let started = expectation(description:"Checking the current pin")
        var pending: PollProtocol?
        PollProtocol.onList = { pending = $0; started.fulfill() }
        let click = Task { try await model.openNoticeSource(source, notice:notice, reference:reference, account:model.accountGeneration) }
        await fulfillment(of:[started],timeout:3)
        model.posts = []
        try XCTUnwrap(pending).finish(["success":true,"data":["posts":[PollProtocol.post]]])
        do { try await click.value; XCTFail("Opened a superseded pin") } catch is CancellationError {}
        XCTAssertNil(model.threadRoot)
    }

    func testReplacingNoticeWhileItsPollIsLoadingDiscardsTheOldResponse() async throws {
        let model = try await model(), source = try post()
        let initial = try notice(["event":"post.vote.close","post_id":source.id])
        let reference = try XCTUnwrap(initial.noticeReference)
        model.posts = [initial]
        let started = expectation(description: "Reading the referenced poll")
        var pending: PollProtocol?
        PollProtocol.onList = { pending = $0; started.fulfill() }
        let operation = Task { try await model.resolveNotice(initial, reference: reference) }
        await fulfillment(of:[started],timeout:3)
        model.posts = [try notice(["event":"post.vote.update","post_id":source.id+1])]
        try XCTUnwrap(pending).finish(["success":true,"data":["posts":[PollProtocol.post]]])
        do { _ = try await operation.value; XCTFail("Accepted a retired notice") } catch is CancellationError {}
        XCTAssertFalse(model.canReadNotice(initial, reference:reference))
    }

    func testVisiblePollDeadlinesRefreshControlsAcrossConsecutiveClosures() async throws {
        let model = try await model(), base = try XCTUnwrap(try post().props?.vote)
        let now = Date()
        func closing(after delay: TimeInterval) -> ChatPoll {
            var options = base.options
            options.expire_at = now.addingTimeInterval(delay).timeIntervalSince1970 * 1000
            return ChatPoll(state: "open", options: options, choices: base.choices)
        }
        let first = closing(after: 0.3), second = closing(after: 0.9)
        let firstClosed = expectation(description: "First poll closed"), secondClosed = expectation(description: "Second poll closed")
        var sawFirst = false, sawSecond = false
        let observation = model.objectWillChange.sink {
            if !sawFirst, !model.pollIsOpen(first) { sawFirst = true; firstClosed.fulfill() }
            if !sawSecond, !model.pollIsOpen(second) { sawSecond = true; secondClosed.fulfill() }
        }
        defer { observation.cancel() }
        XCTAssertTrue(model.pollIsOpen(second))
        XCTAssertTrue(model.pollIsOpen(first))
        await fulfillment(of: [firstClosed, secondClosed], timeout: 5, enforceOrder: true)
    }

    func testRelativePollCreationAndOwnerEditUseFixedNASDeadlinesAcrossReadback() async throws {
        let model = try await model()
        PollProtocol.serverTime = (Date().timeIntervalSince1970 - 86400) * 1000
        var draft = ChatPollDraft()
        draft.question = "When?"
        draft.choices = [.init(text: "Morning"), .init(text: "Evening")]
        draft.expires = true
        draft.closingDelay = .tenMinutes
        var writes: [String] = []
        PollProtocol.observer = { api, fields in
            if api == "SYNO.Chat.Post.Vote", let method = fields["method"], ["create", "set"].contains(method) { writes.append(method) }
        }
        let created = try await model.createPoll(draft, submittedAt: Date(timeIntervalSinceNow: -120))
        let poll = try XCTUnwrap(created.props?.vote)
        XCTAssertEqual(poll.options.expire_at, PollProtocol.serverTime + 480000, accuracy: 2000)
        XCTAssertTrue(model.pollIsOpen(poll))
        XCTAssertTrue(model.canManagePoll(created))
        var edit = ChatPollDraft(details: try await model.pollDetails(created))
        XCTAssertNil(edit.closingDelay)
        edit.closingDelay = .twentyMinutes
        PollProtocol.afterOwnerWrite = { request in
            request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
        }
        let updated = try await model.updatePoll(created, action: .edit(edit), submittedAt: Date(timeIntervalSinceNow: -120))
        XCTAssertEqual(updated.poll.options.expire_at, PollProtocol.serverTime + 1080000, accuracy: 2000)
        XCTAssertEqual(writes, ["create", "set"])
    }

    func testExpiredRelativePollAndUnavailableClockLeaveCreationUnsent() async throws {
        let model = try await model()
        var draft = ChatPollDraft()
        draft.question = "When?"
        draft.choices = [.init(text: "Morning"), .init(text: "Evening")]
        draft.expires = true
        draft.closingDelay = .tenMinutes
        var writes = 0
        PollProtocol.observer = { api, fields in if api == "SYNO.Chat.Post.Vote", fields["method"] == "create" { writes += 1 } }
        for time in [0.0, Date().timeIntervalSince1970 * 1000] {
            PollProtocol.serverTime = time
            do {
                _ = try await model.createPoll(draft, submittedAt: Date(timeIntervalSinceNow: -601))
                XCTFail("Created a poll with an unavailable or elapsed relative deadline")
            } catch let failure as ChatPollCreationFailure { XCTAssertTrue(failure.knownUnsent) }
        }
        XCTAssertEqual(writes, 0)
        XCTAssertNil(model.pendingPollCreations[93])
        draft.expires = false
        let created = try await model.createPoll(draft)
        XCTAssertEqual(created.props?.vote?.options.expire_at, 0)
    }

    func testPollSoftDeletionUsesDedicatedEndpointAndConfirmsExactRootOrReply() async throws {
        for thread in [Int64(0), 900] {
            PollProtocol.post = try fixture()
            PollProtocol.post["thread_id"] = thread
            let model = try await model(), original = try post()
            model.draft = "Keep local text"
            var calls: [String] = []
            var scopes: [String?] = []
            PollProtocol.observer = { api, fields in
                let method = fields["method"] ?? ""
                calls.append(api + "." + method)
                if method == "list" { scopes.append(fields["thread_id"]) }
                if method == "delete" {
                    XCTAssertEqual(api,"SYNO.Chat.Post.Vote")
                    XCTAssertEqual(fields["version"],"1")
                    XCTAssertEqual(fields["post_id"],String(original.id))
                    XCTAssertEqual(fields["real_delete"],"false")
                }
            }
            PollProtocol.onDelete = { request in
                PollProtocol.onList = { $0.finish(["success":true,"data":["posts":[]]]) }
                request.finish(["success":true,"data":[:]])
            }
            XCTAssertTrue(model.canManagePoll(original))
            XCTAssertFalse(model.canEditOrDeleteMessage(original))
            try await model.deletePoll(original,account:model.accountGeneration)
            XCTAssertEqual(calls,["SYNO.Chat.Post.list","SYNO.Chat.Post.Vote.delete","SYNO.Chat.Post.list"])
            XCTAssertEqual(scopes,Array(repeating:thread == 0 ? nil : String(thread),count:2))
            XCTAssertFalse(model.canReadPoll(original))
            XCTAssertFalse(model.posts.contains { $0.id == original.id })
            XCTAssertEqual(model.draft,"Keep local text")
            PollProtocol.onList = nil;PollProtocol.onDelete = nil;PollProtocol.observer = nil
            model.signOutLocally()
        }
    }

    func testLostDeletionResponseRequiresAbsenceOrMatchingTombstone() async throws {
        for outcome in ["tombstone","unchanged","wrong identity","duplicate","rejected"] {
            PollProtocol.post = try fixture()
            let model = try await model(), original = try post()
            var writes = 0, readbacks = 0
            PollProtocol.onDelete = { request in
                writes += 1
                PollProtocol.onList = { read in
                    readbacks += 1
                    var row = PollProtocol.post
                    if outcome != "unchanged" { row["delete_at"] = 5000 }
                    if outcome == "wrong identity" { row["creator_id"] = 999 }
                    read.finish(["success":true,"data":["posts":outcome == "duplicate" ? [row,row]:[row]]])
                }
                if outcome == "rejected" { request.finish(["success":false,"error":["code":551]]) }
                else { request.client?.urlProtocol(request,didFailWithError:URLError(.networkConnectionLost)) }
            }
            do { try await model.deletePoll(original,account:model.accountGeneration);XCTAssertEqual(outcome,"tombstone") }
            catch { XCTAssertNotEqual(outcome,"tombstone") }
            XCTAssertEqual(writes,1)
            XCTAssertEqual(readbacks,outcome == "rejected" ? 0:1)
            XCTAssertEqual(model.canReadPoll(original),outcome != "tombstone")
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
            PollProtocol.onList = nil;PollProtocol.onDelete = nil
            model.signOutLocally()
        }
    }

    func testPollDeletionRechecksConfirmationAndCurrentSessionBeforeWriting() async throws {
        for change in ["closed","other creator","question changed","expired","navigation","account","duplicate"] {
            PollProtocol.post = try fixture()
            let model = try await model(), original = try post(), generation = model.accountGeneration
            let started = expectation(description:"Read the confirmed poll")
            var pending: PollProtocol?
            var writes = 0
            PollProtocol.onList = { pending = $0;started.fulfill() }
            PollProtocol.onDelete = { writes += 1;$0.finish(["success":false,"error":["code":551]]) }
            let operation = Task { try await model.deletePoll(original, account:generation) }
            await fulfillment(of:[started],timeout:3)
            var row = PollProtocol.post
            var props = try XCTUnwrap(row["props"] as? [String:Any])
            var poll = try XCTUnwrap(props["vote"] as? [String:Any])
            switch change {
            case "closed": poll["state"] = "close"
            case "other creator": row["creator_id"] = 11
            case "question changed": row["message"] = "Different question"
            case "expired":
                var options = try XCTUnwrap(poll["options"] as? [String:Any]);options["expire_at"] = 1;poll["options"] = options
            case "navigation": model.selection = nil
            case "account": model.signOutLocally()
            default:
                do { try await model.deletePoll(original,account:generation);XCTFail("Duplicate accepted") } catch {}
                poll["state"] = "close"
            }
            props["vote"] = poll;row["props"] = props
            try XCTUnwrap(pending).finish(["success":true,"data":["posts":[row]]])
            do { try await operation.value;XCTFail("Changed poll was deleted") } catch {}
            XCTAssertEqual(writes,0)
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
            PollProtocol.onList = nil;PollProtocol.onDelete = nil
            model.signOutLocally()
        }
    }

    func testCreatorActionsRequireTheReviewedPollAndThread() async throws {
        PollProtocol.post["thread_id"] = 900
        let model = try await model(), reviewed = try post()
        defer { model.signOutLocally() }
        model.draft = "Independent conversation draft"
        var writes = 0
        PollProtocol.observer = { api, fields in
            if api == "SYNO.Chat.Post.Vote", fields["method"] != "get_choices" { writes += 1 }
        }
        for key in ["thread_id", "creator_id", "create_at", "message"] {
            let previous = PollProtocol.post[key]
            PollProtocol.post[key] = key == "message" ? "A different question" : 901 as Any
            do {
                _ = try await model.updatePoll(reviewed, action: .close)
                XCTFail("Closed a changed poll: \(key)")
            } catch {}
            PollProtocol.post[key] = previous
        }
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(model.canManagePoll(reviewed))
        let closed = try await model.updatePoll(reviewed, action: .close)
        XCTAssertFalse(model.canManagePoll(closed.post))
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(model.draft, "Independent conversation draft")
    }

    func testLostPollOwnerResponseUsesOneVerifiedReadbackWithoutResending() async throws {
        for method in ["set", "close"] {
            for outcome in ["applied", "unchanged", "wrong thread", "rejected"] {
                PollProtocol.post = try fixture()
                let model = try await model(), original = try post()
                defer { model.signOutLocally() }
                var draft = ChatPollDraft(details: try await model.pollDetails(original))
                draft.allowAdd.toggle()
                let prior = PollProtocol.post
                var writes = 0, readbacks = 0
                PollProtocol.observer = { api, fields in
                    if api == "SYNO.Chat.Post.Vote", fields["method"] == method { writes += 1 }
                    if writes > 0, api == "SYNO.Chat.Post", fields["method"] == "list" { readbacks += 1 }
                }
                PollProtocol.errorOnWrite = outcome == "rejected"
                PollProtocol.afterOwnerWrite = { request in
                    if outcome == "unchanged" { PollProtocol.post = prior }
                    if outcome == "wrong thread" { PollProtocol.post["thread_id"] = 900 }
                    request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
                }
                model.draft = "Independent draft"
                do {
                    let updated = try await model.updatePoll(original, action: method == "set" ? .edit(draft) : .close)
                    XCTAssertEqual(outcome, "applied")
                    if method == "set" { XCTAssertEqual(updated.poll.options.add_option, draft.allowAdd) }
                    else { XCTAssertEqual(updated.poll.state, "close") }
                    XCTAssertEqual(model.posts.first?.props?.vote, updated.post.props?.vote)
                } catch {
                    XCTAssertNotEqual(outcome, "applied")
                    XCTAssertEqual(model.posts.first?.props?.vote, original.props?.vote)
                }
                XCTAssertEqual(writes, 1)
                XCTAssertEqual(readbacks, outcome == "rejected" ? 0 : 1)
                XCTAssertTrue(model.pendingMessageActions.isEmpty)
                XCTAssertEqual(model.draft, "Independent draft")
                PollProtocol.afterOwnerWrite = nil
                PollProtocol.errorOnWrite = false
                PollProtocol.observer = nil
            }
        }
    }

    func testNASPollDecodesStringChoiceIDsAndResultOrderWithoutInventingVoters() throws {
        let value = try post();let poll = try XCTUnwrap(value.props?.vote)
        XCTAssertEqual(value.type,"vote");XCTAssertTrue(poll.isOpen());XCTAssertTrue(poll.options.multiple)
        XCTAssertTrue(poll.choices[0].id.contains("-"));XCTAssertEqual(poll.totalSelections,0)
        let choices = [ChatPollChoice(id:"a",text:"A",count:1),ChatPollChoice(id:"b",text:"B",count:3),ChatPollChoice(id:"c",text:"C",count:3)]
        let closed = ChatPoll(state:"close",options:poll.options,choices:choices)
        XCTAssertEqual(closed.results(at: Date()).map(\.id),["b","c","a"]);XCTAssertTrue(closed.selected(by:10).isEmpty)
        XCTAssertThrowsError(try poll.replacingChoices([choices[0],choices[0]]))
    }
    func testPollRanksPreserveTiesAndSwitchAtTheExactDeadline() throws {
        let deadline = Date(timeIntervalSince1970: 1800000000)
        var options = try XCTUnwrap(try post().props?.vote?.options)
        options.expire_at = deadline.timeIntervalSince1970 * 1000
        let counts = [0, 5, 0, 5, 2, 1, 2]
        let choices = counts.enumerated().map { ChatPollChoice(id: String($0.offset), text: "Option", count: $0.element) }
        let poll = ChatPoll(state: "open", options: options, choices: choices)
        let open = poll.results(at: deadline.addingTimeInterval(-1))
        XCTAssertEqual(open.map(\.id), choices.map(\.id))
        XCTAssertTrue(open.allSatisfy { $0.rank == nil })
        let closed = poll.results(at: deadline)
        XCTAssertEqual(closed.map(\.id), ["1", "3", "4", "6", "5", "0", "2"])
        XCTAssertEqual(closed.map(\.rank), [1, 1, 3, 3, 5, 6, 6])
        let manual = ChatPoll(state: "close", options: options, choices: choices)
        XCTAssertEqual(manual.results(at: .distantPast).map(\.rank), closed.map(\.rank))
    }

    func testPollDraftUsesOfficialUTF16LimitUniqueTrimmedOptionsAndFutureExpiry() throws {
        var draft = ChatPollDraft();draft.question = String(repeating:"😀",count:60);draft.choices = [.init(text:" A "),.init(text:"B"),.init(text:" ")]
        let valid = try draft.validated();XCTAssertEqual(valid.choices.map(\.text),["A","B"])
        draft.question += "x";XCTAssertThrowsError(try draft.validated());draft.question = "Question"
        draft.choices[1].text = "A";XCTAssertThrowsError(try draft.validated());draft.choices[1].text = "B"
        draft.expires = true;draft.expiry = Date().addingTimeInterval(-1);XCTAssertThrowsError(try draft.validated())
        draft.expiry = Date().addingTimeInterval(3600);XCTAssertNoThrow(try draft.validated())
    }
    func testCreateVoteAndEditWireUseStructuredObjectsAndPartialEditOmitsFrozenFields() async throws {
        let api = try await client();var calls:[[String:String]] = [];PollProtocol.observer = { _,fields in calls.append(fields) }
        var draft = ChatPollDraft();draft.question = "Question";draft.choices = [.init(text:"A"),.init(text:"B")];draft.multiple = true
        _ = try await api.createPoll(channelID:93,draft:draft)
        let choices = try await api.pollChoices(postID:399431958754)
        try await api.votePoll(postID:399431958754,choices:[choices[0].id],connectionID:"synthetic-connection")
        try await api.votePoll(postID:399431958754,choices:[],connectionID:nil)
        try await api.addPollOption(postID:399431958754,text:" C ",connectionID:"synthetic-connection")
        try await api.editPoll(postID:399431958754,channelID:93,draft:draft,full:false)
        try await api.closePoll(postID:399431958754)
        let first = calls[0]
        XCTAssertEqual(first["method"],"create");XCTAssertEqual(first["version"],"1")
        let options = try JSONSerialization.jsonObject(with:Data(first["options"]!.utf8)) as! [String:Any]
        XCTAssertEqual(options["multiple"] as? Bool,true);XCTAssertEqual(options["anonymous"] as? Bool,false)
        XCTAssertEqual(try JSONSerialization.jsonObject(with:Data(first["choices"]!.utf8)) as? [[String:String]],[["text":"A"],["text":"B"]])
        XCTAssertEqual(calls[2]["conn_id"],#""synthetic-connection""#);XCTAssertEqual(calls[3]["choice_ids"],"[]")
        XCTAssertEqual(calls[4]["text"],#""C""#)
        XCTAssertNil(calls[5]["message"]);XCTAssertNil(calls[5]["choices"])
        let partial = try JSONSerialization.jsonObject(with:Data(calls[5]["options"]!.utf8)) as! [String:Any]
        XCTAssertNil(partial["anonymous"]);XCTAssertNil(partial["multiple"])
    }
    func testCanonicalMultipleVotingWithdrawalAndAddedOptionUpdateModel() async throws {
        let model = try await model(),target = try post();let ids = try XCTUnwrap(target.props?.vote?.choices.map(\.id))
        let voted = try await model.updatePoll(target,action:.vote(ids))
        XCTAssertEqual(voted.poll.selected(by:10),ids);XCTAssertEqual(voted.poll.totalSelections,2)
        let withdrawn = try await model.updatePoll(target,action:.vote([]));XCTAssertEqual(withdrawn.poll.totalSelections,0)
        let added = try await model.updatePoll(target,action:.addOption("Native option C"));XCTAssertEqual(added.poll.choices.last?.text,"Native option C")
        XCTAssertEqual(model.posts.first?.props?.vote?.choices.count,3);XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }
    func testPolicyRejectsInvalidChoicesWrongAuthorAndEncryptedChannelBeforeWrite() async throws {
        let model = try await model(),target = try post();var writes = 0;PollProtocol.observer = { api,f in if api == "SYNO.Chat.Post.Vote",f["method"] != "get_choices" { writes += 1 } }
        do { _ = try await model.updatePoll(target,action:.vote(["missing"]));XCTFail() } catch { }
        do { _ = try await model.updatePoll(target,action:.addOption("Native option A"));XCTFail() } catch { }
        PollProtocol.post["creator_id"] = 11
        do { _ = try await model.updatePoll(target,action:.close);XCTFail() } catch { }
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Encrypted","type":"private","encrypted":true,"unread":0}"#.utf8))]
        do { _ = try await model.updatePoll(target,action:.vote([]));XCTFail() } catch { }
        XCTAssertEqual(writes,0);XCTAssertFalse(model.canCreatePoll);XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }
    func testVotesFreezeQuestionChoicesAndAnonymityButKeepAllowedOptionSettingsEditable() async throws {
        let model = try await model(),target = try post();let id = try XCTUnwrap(target.props?.vote?.choices[0].id)
        let voted = try await model.updatePoll(target,action:.vote([id]));var draft = ChatPollDraft(details:voted)
        draft.question = "Changed after vote"
        do { _ = try await model.updatePoll(target,action:.edit(draft));XCTFail() } catch let error as ChatPollError { XCTAssertTrue(error.message.contains("Votes have arrived")) }
        draft = ChatPollDraft(details:voted);draft.allowAdd = false
        let changed = try await model.updatePoll(target,action:.edit(draft));XCTAssertFalse(changed.poll.options.add_option);XCTAssertEqual(changed.post.message,target.message)
        let closed = try await model.updatePoll(target,action:.close);XCTAssertFalse(closed.poll.isOpen())
        do { _ = try await model.updatePoll(target,action:.vote([]));XCTFail() } catch { }
    }
    func testServerFailureDoesNotOptimisticallyVoteOrRetryCreates() async throws {
        let model = try await model(),target = try post();PollProtocol.errorOnWrite = true;var writes = 0
        PollProtocol.observer = { api,f in if api == "SYNO.Chat.Post.Vote",f["method"] != "get_choices" { writes += 1 } }
        do { _ = try await model.updatePoll(target,action:.vote([target.props!.vote!.choices[0].id]));XCTFail() } catch { }
        XCTAssertEqual(model.posts[0].props?.vote?.totalSelections,0);XCTAssertTrue(model.pendingMessageActions.isEmpty)
        var draft = ChatPollDraft();draft.question = "Question";draft.choices = [.init(text:"A"),.init(text:"B")]
        do { _ = try await model.createPoll(draft);XCTFail() } catch { }
        XCTAssertEqual(writes,2);XCTAssertFalse(model.sending)
    }
    func testSuccessfulEnvelopeWithoutCanonicalPollChangeIsNotConfirmation() async throws {
        let model = try await model(),target = try post();PollProtocol.ignoreWrites = true
        for action in [ChatPollAction.vote([target.props!.vote!.choices[0].id]),.addOption("Unconfirmed option"),.close] {
            do { _ = try await model.updatePoll(target,action:action);XCTFail("Unchanged canonical poll was accepted") } catch ChatAPIError.invalidResponse { }
        }
        XCTAssertEqual(model.posts[0].props?.vote?.totalSelections,0);XCTAssertTrue(model.posts[0].props!.vote!.isOpen())
    }
    func testStateOnlyDeletionClearsOpenResultsAndRetainsTheMessageAndDraft() async throws {
        let model = try await model(), original = try post(), store = NativePollStore()
        model.draft = "Unsent message"
        store.refresh(model: model, post: original)
        await store.task?.value
        XCTAssertNotNil(store.details)
        var props = try XCTUnwrap(PollProtocol.post["props"] as? [String: Any])
        props["vote"] = ["state": "delete"]
        PollProtocol.post["props"] = props
        var methods: [String] = []
        PollProtocol.observer = { _, fields in methods.append(fields["method"] ?? "") }
        store.refresh(model: model, post: original)
        await store.task?.value
        XCTAssertNil(store.details)
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.failure, "This poll is no longer available.")
        let retained = try XCTUnwrap(model.posts.first { $0.id == original.id })
        XCTAssertTrue(retained.isDeletedPoll)
        XCTAssertEqual(retained.message, original.message)
        XCTAssertFalse(model.deletedPostIDs.contains(original.id))
        XCTAssertFalse(model.canReadPoll(original))
        XCTAssertFalse(model.canSaveAttachment(original))
        do { _ = try await model.updatePoll(original, action: .vote([])); XCTFail("Deleted poll accepted a vote") } catch {}
        XCTAssertEqual(methods, ["list"])
        XCTAssertEqual(model.draft, "Unsent message")
    }

    func testDeletedPollDiscardsRetainedResultsAndLivePollRequiresItsFields() throws {
        var props = try XCTUnwrap(PollProtocol.post["props"] as? [String: Any])
        var vote = try XCTUnwrap(props["vote"] as? [String: Any])
        vote["state"] = "delete"
        props["vote"] = vote
        PollProtocol.post["props"] = props
        let removed = try post()
        XCTAssertTrue(removed.isDeletedPoll)
        XCTAssertTrue(try XCTUnwrap(removed.props?.vote).choices.isEmpty)
        XCTAssertNil(ChatChannelPreviewContent.poll(removed))
        for state in ["open", "close"] {
            XCTAssertThrowsError(try JSONDecoder().decode(ChatPoll.self, from: json(["state": state])))
        }
    }

    func testOwnerDeletionRetainsThePostWhenOnlyThePollWasRemoved() async throws {
        let model = try await model(), original = try post()
        var calls = 0
        PollProtocol.onDelete = { request in
            calls += 1
            var props = PollProtocol.post["props"] as! [String: Any]
            props["vote"] = ["state":"delete"]
            PollProtocol.post["props"] = props
            request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
        }
        try await model.deletePoll(original, account: model.accountGeneration)
        let retained = try XCTUnwrap(model.posts.first { $0.id == original.id })
        XCTAssertTrue(retained.isDeletedPoll)
        XCTAssertEqual(retained.message, original.message)
        XCTAssertFalse(model.deletedPostIDs.contains(original.id))
        XCTAssertFalse(model.canManagePoll(original))
        XCTAssertEqual(calls, 1)
    }

    func testDeletedPollOutlastsOverlappingPagesAndDelayedChoices() async throws {
        let model = try await model(), original = try post(), store = NativePollStore()
        let started = expectation(description: "choices requested")
        PollProtocol.hold = true
        PollProtocol.observer = { _, fields in if fields["method"] == "get_choices" { started.fulfill() } }
        store.refresh(model: model, post: original)
        let pending = store.task
        await fulfillment(of: [started], timeout: 3)
        var props = try XCTUnwrap(PollProtocol.post["props"] as? [String: Any])
        props["vote"] = ["state": "delete"]
        PollProtocol.post["props"] = props
        PollProtocol.post["update_at"] = 0
        let removed = try post()
        model.posts = ChatTimeline.merge([original], [removed])
        XCTAssertTrue(model.posts.first?.isDeletedPoll == true)
        XCTAssertTrue(ChatTimeline.merge(model.posts, [original]).first?.isDeletedPoll == true)
        let request = try XCTUnwrap(PollProtocol.held)
        request.finish(["success": true, "data": ["choices": [["id":"stale","text":"Old choice","count":3]]]])
        await pending?.value
        XCTAssertNil(store.details)
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.failure, "This poll is no longer available.")
    }

    func testClearingPollStoreCancelsPendingResultAndCannotRestoreAfterSignOut() async throws {
        let model = try await model(),target = try post(),store = NativePollStore()
        model.pollDrafts[93] = ChatPollDraft()
        let started = expectation(description:"Poll choices loading")
        PollProtocol.hold = true;PollProtocol.observer = { _,f in if f["method"] == "get_choices" { started.fulfill() } }
        store.refresh(model:model,post:target);let task = store.task
        await fulfillment(of:[started],timeout:2);store.clear();model.signOutLocally();await task?.value
        XCTAssertNil(store.details);XCTAssertNil(store.failure);XCTAssertFalse(store.busy);XCTAssertTrue(model.pollDrafts.isEmpty)
    }
}

private final class PollProtocol:URLProtocol {
    static var post:[String:Any] = [:]
    static var serverTime: Double = 0
    static var afterOwnerWrite: ((PollProtocol) -> Void)?
    static var onDelete: ((PollProtocol) -> Void)?
    static var onList: ((PollProtocol) -> Void)?
    static var observer:((String,[String:String])->Void)?
    static var hold = false
    static var held:PollProtocol?
    static var errorOnWrite = false
    static var ignoreWrites = false
    override class func canInit(with request:URLRequest)->Bool { true }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty,let stream = request.httpBodyStream { stream.open();defer { stream.close() };var b = [UInt8](repeating:0,count:2048);while stream.hasBytesAvailable { let n = stream.read(&b,maxLength:b.count);if n<=0 { break };bytes.append(contentsOf:b.prefix(n)) } }
        var query = URLComponents();query.percentEncodedQuery = String(decoding:bytes,as:UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last })
        let api = request.url!.lastPathComponent,method = fields["method"] ?? ""
        do {
            if request.url!.path.contains("SYNO.API.Info") { finish(["success":true,"data":Dictionary(uniqueKeysWithValues:["SYNO.Chat.Post.Vote","SYNO.Chat.Post","SYNO.Chat.User","SYNO.Chat.Channel","SYNO.Chat.Misc","SYNO.Chat.Admin.Setting"].map { ($0,["path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"] as [String:Any]) })]);return }
            Self.observer?(api,fields)
            var result:[String:Any] = [:]
            switch (api,method) {
            case ("SYNO.Chat.User","list"):result = ["users":[["user_id":10,"username":"synthetic","nickname":"Peter"],["user_id":11,"username":"peer","nickname":"Peer"]]]
            case ("SYNO.Chat.Channel","list"):result = ["channels":[["channel_id":93,"name":"Peter","type":"public","encrypted":false,"unread":0]]]
            case ("SYNO.Chat.Misc","ntp"):result = ["time":Self.serverTime]
            case ("SYNO.Chat.Misc",_):result = ["acls":[]]
            case ("SYNO.Chat.Admin.Setting",_):result = ["hide_post_url_preview":true]
            case ("SYNO.Chat.Post","list"):
                if let onList = Self.onList { onList(self);return };result = ["posts":[Self.post]]
            case ("SYNO.Chat.Post.Vote","delete"):
                if let onDelete = Self.onDelete { onDelete(self);return };finish(["success":false,"error":["code":400]]);return
            case ("SYNO.Chat.Post.Vote",_):
                if Self.ignoreWrites,method != "get_choices" { finish(["success":true,"data":[:]]);return }
                if Self.errorOnWrite,method != "get_choices" { finish(["success":false,"error":["code":551]]);return }
                var props = Self.post["props"] as! [String:Any],poll = props["vote"] as! [String:Any],choices = poll["choices"] as! [[String:Any]],options = poll["options"] as! [String:Any]
                func field(_ key:String) throws -> Any { try JSONSerialization.jsonObject(with:Data(fields[key]!.utf8),options:.fragmentsAllowed) }
                if method == "get_choices",Self.hold { Self.held = self;return }
                switch method {
                case "get_choices":result = ["choices":choices]
                case "create":Self.post["message"] = try field("message");choices = (try field("choices") as! [[String:Any]]).enumerated().map { ["id":"new-\($0.offset)","text":$0.element["text"]!,"count":0,"voters":[]] };poll["options"] = try field("options")
                case "vote":let ids = try field("choice_ids") as! [String];choices = choices.map { value in var c = value;let voted = ids.contains(c["id"] as! String);c["count"] = voted ? 1 : 0;c["voters"] = voted ? [10] : [];return c }
                case "create_option":choices.append(["id":"added","text":try field("text"),"count":0,"voters":[]])
                case "close":poll["state"] = "close"
                case "set":for (key,value) in try field("options") as! [String:Any] { options[key] = value };poll["options"] = options
                default:break
                }
                poll["choices"] = choices;props["vote"] = poll;Self.post["props"] = props
                if (method == "set" || method == "close"), let handler = Self.afterOwnerWrite { handler(self); return }
                if method == "create" { result = Self.post }
            default:finish(["success":false,"error":["code":400]]);return
            }
            finish(["success":true,"data":result])
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    func finish(_ value:[String:Any]) {
        let bytes = try! JSONSerialization.data(withJSONObject:value)
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:bytes);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { if Self.held === self { Self.held = nil } }
}
