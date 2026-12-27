import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatMessageEditConflictTests:XCTestCase {
    private func fields(_ id:Int64 = 100,message:String = "Original café 😀",revision:Double = 1000,thread:Int64 = 0,deleted:Double = 0)->[String:Any] {
        ["post_id":id,"channel_id":23,"creator_id":10,"message":message,"type":"normal","thread_id":thread,"create_at":1000,"update_at":revision,"delete_at":deleted]
    }
    private func post(_ value:[String:Any]) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:value))
    }
    private func setup() async throws -> NativeChatPreviewModel {
        // A delayed refresh from a retired model must not consume this fixture's next response.
        let host = UUID().uuidString.lowercased() + ".edit-conflict.invalid"
        EditConflictProtocol.activeHost = host
        EditConflictProtocol.writes = 0;EditConflictProtocol.route = nil;EditConflictProtocol.onSettings = nil
        let model = NativeChatPreviewModel(restoreNotificationPreference:false,makeClient:{ session in
            let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [EditConflictProtocol.self]
            return try ChatAPIClient(session:session,network:URLSession(configuration:config))
        },notificationDefaults:nil)
        await model.connect(using:.init(session:.init(baseURL:URL(string:"https://\(host)")!,sid:"synthetic",synoToken:"synthetic"),username:"synthetic",importedFromOfficialApp:false))
        model.selection = 23;model.liveStatus = .live
        XCTAssertTrue(model.connected);XCTAssertEqual(model.userID,10)
        addTeardownBlock { @MainActor in model.signOutLocally();EditConflictProtocol.route = nil;EditConflictProtocol.onSettings = nil }
        return model
    }
    private func begin(_ model:NativeChatPreviewModel,_ value:ChatPost)->UUID {
        model.posts = [value];let owner = UUID();model.beginMessageEditing(owner:owner,post:value);return owner
    }
    private func assertConflict(_ model:NativeChatPreviewModel,file:StaticString = #filePath,line:UInt = #line) {
        XCTAssertEqual(EditConflictProtocol.writes,0,file:file,line:line)
        let text = model.error?.lowercased() ?? ""
        XCTAssertTrue(text.contains("changed") || text.contains("refresh"),file:file,line:line)
    }
    func testEditConfirmationCannotUseAnOlderEchoOfTheSubmittedText() async throws {
        for catchesUp in [false, true] {
            let model = try await setup()
            let baseline = fields(revision: 3000)
            let original = try post(baseline)
            let owner = begin(model, original)
            var reads = 0
            EditConflictProtocol.route = { request in
                if request.method == "set" {
                    request.reply([:])
                } else {
                    reads += 1
                    let revision: Double = catchesUp && reads == 3 ? 4000 : 2000
                    request.reply(["posts": [reads == 1 ? baseline : self.fields(message: "Edited", revision: revision)]])
                }
            }
            let confirmed = await model.edit(original, text: "Edited", owner: owner)
            XCTAssertEqual(confirmed, catchesUp)
            XCTAssertEqual(reads, 3)
            XCTAssertEqual(EditConflictProtocol.writes, 1)
            XCTAssertEqual(model.posts.first?.message, catchesUp ? "Edited" : original.message)
            XCTAssertEqual(model.error == nil, catchesUp)
            XCTAssertEqual(model.activeMessageEditor, owner)
        }
    }

    func testOlderEditConfirmationCannotOverwriteARefreshDuringSave() async throws {
        let model = try await setup()
        let baseline = fields()
        let original = try post(baseline), owner = begin(model, original)
        let refreshed = try post(fields(message: "Newer message", revision: 4000))
        var reads = 0
        EditConflictProtocol.route = { request in
            if request.method == "set" {
                model.posts = [refreshed]
                request.reply([:])
            } else {
                reads += 1
                let row = reads == 1 ? baseline : self.fields(message: "Edited", revision: 2000)
                request.reply(["posts": [row]])
            }
        }
        let confirmed = await model.edit(original, text: "Edited", owner: owner)
        XCTAssertFalse(confirmed)
        XCTAssertEqual(model.posts.first?.message, refreshed.message)
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(EditConflictProtocol.writes, 1)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.activeMessageEditor, owner)
    }

    func testPolicyChangeDuringReadStopsOnlyAnUndispatchedEdit() async throws {
        for revokeAfterWrite in [false, true] {
            let model = try await setup(), original = try post(fields()), owner = begin(model, original)
            let started = expectation(description: "Request paused before its response")
            var held: EditConflictProtocol?
            var canonical = fields()
            var calls: [String] = []
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if request.method == "set" { canonical["message"] = "New text" }
                if held == nil && request.method == (revokeAfterWrite ? "set" : "list") {
                    held = request
                    started.fulfill()
                } else { request.reply(["posts": [canonical]]) }
            }
            let operation = Task { await model.edit(original, text: "New text", owner: owner) }
            await fulfillment(of: [started], timeout: 3)
            model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_edit_message": .bool(false)])))
            try XCTUnwrap(held).reply(revokeAfterWrite ? [:] : ["posts": [canonical]])
            let confirmed = await operation.value
            XCTAssertEqual(confirmed, revokeAfterWrite)
            XCTAssertEqual(calls, revokeAfterWrite ? ["list","set","list"] : ["list"])
            XCTAssertEqual(EditConflictProtocol.writes, revokeAfterWrite ? 1 : 0)
            XCTAssertEqual(model.activeMessageEditor, owner)
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
        }
    }

    func testDeletingAThreadRequiresAcknowledgementEvenWhenItsFirstReplyArrivesDuringReview() async throws {
        let model = try await setup(), original = try post(fields())
        let owner = begin(model, original)
        let ordinary = try XCTUnwrap(model.reviewMessageDeletion(original, inThread: false))
        XCTAssertFalse(ordinary.includesReplies)
        var withReply = fields()
        withReply["comment_count"] = 1
        var calls: [String] = []
        EditConflictProtocol.route = { request in
            calls.append(request.method)
            request.reply(request.method == "list" ? ["posts": [withReply]] : [:])
        }
        await model.delete(ordinary, includingReplies: false)
        XCTAssertEqual(calls, ["list"])
        XCTAssertEqual(model.activeMessageEditor, owner)
        let updated = try XCTUnwrap(model.posts.first)
        XCTAssertEqual(updated.comment_count, 1)
        let thread = try XCTUnwrap(model.reviewMessageDeletion(updated, inThread: false))
        XCTAssertTrue(thread.includesReplies)
        await model.delete(thread, includingReplies: false)
        XCTAssertEqual(calls, ["list"])
        await model.delete(thread, includingReplies: true)
        XCTAssertEqual(calls, ["list", "list", "delete"])
        XCTAssertTrue(model.posts.isEmpty)
        XCTAssertFalse(model.isEditingMessage)
    }

    func testReplacingEditorWhileDeletionIsCheckingCannotDeleteOrCloseItsReplacement() async throws {
        let model = try await setup(), original = try post(fields()), owner = begin(model, original)
        let review = try XCTUnwrap(model.reviewMessageDeletion(original, inThread: false))
        let started = expectation(description: "Deletion preflight")
        var held: EditConflictProtocol?
        var calls: [String] = []
        EditConflictProtocol.route = { request in
            calls.append(request.method)
            if request.method == "list" { held = request; started.fulfill() }
            else { request.reply([:]) }
        }
        let task = Task { await model.delete(review, includingReplies: false) }
        await fulfillment(of: [started], timeout: 2)
        model.beginMessageEditing(owner: owner, post: original)
        try XCTUnwrap(held).reply(["posts": [fields()]])
        await task.value
        XCTAssertEqual(calls, ["list"])
        XCTAssertEqual(model.posts.first?.id, original.id)
        XCTAssertEqual(model.activeMessageEditor, owner)
        XCTAssertFalse(model.canConfirmMessageDeletion(review))
        XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }

    func testDeletionRefusesAChangedSourceAndRetainsAnEditAfterRejection() async throws {
        for changed in [true, false] {
            let model = try await setup(), original = try post(fields()), owner = begin(model, original)
            let review = try XCTUnwrap(model.reviewMessageDeletion(original, inThread: false))
            var calls: [String] = []
            let row = changed ? fields(message: "Remote revision", revision: 2000) : fields()
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if request.method == "list" { request.reply(["posts": [row]]) }
                else { request.reject() }
            }
            await model.delete(review, includingReplies: false)
            XCTAssertEqual(calls, changed ? ["list"] : ["list", "delete"])
            XCTAssertEqual(model.activeMessageEditor, owner)
            XCTAssertEqual(model.posts.first?.message, row["message"] as? String)
            XCTAssertNotNil(model.error)
            if !changed { XCTAssertEqual(model.error, ChatAPIError.server(407).message()) }
            model.signOutLocally()
        }
    }

    func testLostDeletionResponseRequiresTheExactDeletedSource() async throws {
        let originalFields = fields()
        let tombstone = fields(deleted: 2000)
        let foreignCreator = tombstone.merging(["creator_id": 11]) { _, new in new }
        let wrongParent = tombstone.merging(["thread_id": 77]) { _, new in new }
        let differentCreation = tombstone.merging(["create_at": 999]) { _, new in new }
        let cases: [(rows: [[String: Any]]?, confirmed: Bool)] = [
            ([tombstone], true), ([originalFields], false), ([], false), (nil, false),
            ([foreignCreator], false), ([wrongParent], false), ([differentCreation], false),
            ([tombstone, tombstone], false)
        ]
        for outcome in cases {
            let model = try await setup(), original = try post(originalFields), owner = begin(model, original)
            let review = try XCTUnwrap(model.reviewMessageDeletion(original, inThread: false))
            var calls: [String] = []
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if calls.count == 1 { request.reply(["posts": [originalFields]]) }
                else if request.method == "delete" { request.fail() }
                else if let rows = outcome.rows { request.reply(["posts": rows]) }
                else { request.fail() }
            }
            await model.delete(review, includingReplies: false)
            XCTAssertEqual(calls, ["list", "delete", "list"])
            XCTAssertEqual(model.posts.isEmpty, outcome.confirmed)
            XCTAssertEqual(model.activeMessageEditor, outcome.confirmed ? nil : owner)
            XCTAssertEqual(model.error == nil, outcome.confirmed)
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
            model.signOutLocally()
        }
    }

    func testHeldDeletionReadbackCannotRemoveANewerRevisionOrReplacementEditor() async throws {
        for replaceEditor in [false, true] {
            let model = try await setup(), original = try post(fields()), owner = begin(model, original)
            let review = try XCTUnwrap(model.reviewMessageDeletion(original, inThread: false))
            let started = expectation(description: "Checking deletion after a lost response")
            var held: EditConflictProtocol?
            var calls: [String] = []
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                switch calls.count {
                case 1: request.reply(["posts": [self.fields()]])
                case 2: request.fail()
                case 3: held = request; started.fulfill()
                default: request.reply(["posts": [self.fields(message: "Newer revision", revision: 4000)]])
                }
            }
            let task = Task { await model.delete(review, includingReplies: false) }
            await fulfillment(of: [started], timeout: 3)
            XCTAssertTrue(model.pendingMessageActions.contains(original.id))
            await model.delete(review, includingReplies: false)
            if replaceEditor {
                model.beginMessageEditing(owner: owner, post: original)
            } else {
                model.handleLiveEvent(.init(name: "client.post.update", payload: .object(["channel_id": .integer(23), "post_id": .integer(100)])))
                for update in Array(model.eventTasks.values) { await update.value }
            }
            try XCTUnwrap(held).reply(["posts": [fields(deleted: 2000)]])
            await task.value
            XCTAssertEqual(model.posts.first?.message, replaceEditor ? original.message : "Newer revision")
            XCTAssertEqual(model.activeMessageEditor, owner)
            XCTAssertEqual(model.error == nil, replaceEditor)
            XCTAssertEqual(calls, replaceEditor ? ["list", "delete", "list"] : ["list", "delete", "list", "list"])
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
            model.signOutLocally()
        }
    }

    func testDisabledAndExpiredPostsCannotBeEditedOrDeleted() async throws {
        let model = try await setup(), value = try post(fields())
        var calls: [String] = []
        EditConflictProtocol.route = { calls.append($0.method); $0.reply([:]) }
        for update: [String: ChatJSON] in [["allow_edit_message": .bool(true), "allow_edit_message_time_within_min": .integer(1)], ["allow_edit_message": .bool(false)],
                                           ["hide_post_url_preview": .bool(true)]] {
            model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(update)))
            XCTAssertFalse(model.canEditOrDeleteMessage(value))
            let saved = await model.edit(value, text: "Change")
            XCTAssertFalse(saved)
            await model.delete(value)
            XCTAssertTrue(calls.isEmpty)
        }
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_edit_message": .bool(true)])))
        XCTAssertTrue(model.canEditOrDeleteMessage(value), "A fresh enabled record without a time window permits old messages")
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_edit_message_time_within_min": .integer(-1)])))
        XCTAssertFalse(model.canEditOrDeleteMessage(value), "The new record omits edit permission")
    }

    func testReconnectCannotRestorePermissionFromAReplacedSettingsRecord() async throws {
        for update: [String: ChatJSON] in [["hide_post_url_preview": .bool(true)], ["allow_edit_message": .bool(false)],
                                           ["allow_edit_message": .bool(true)], ["allow_edit_message": .bool(true), "allow_edit_message_time_within_min": .integer(1)]] {
            let model = try await setup(), value = try post(fields())
            let started = expectation(description: "Read settings during reconnect")
            var held: EditConflictProtocol?
            EditConflictProtocol.onSettings = { request in held = request; started.fulfill() }
            model.resyncAfterConnection()
            await fulfillment(of: [started], timeout: 3)
            XCTAssertFalse(model.canEditOrDeleteMessage(value))
            model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(update)))
            let reads = Array(model.eventTasks.values)
            try XCTUnwrap(held).reply(["allow_edit_message": true, "allow_edit_message_time_within_min": 0])
            for task in reads { await task.value }
            model.liveStatus = .live
            XCTAssertEqual(model.canEditOrDeleteMessage(value), update["allow_edit_message"] == .bool(true) && update["allow_edit_message_time_within_min"] == nil)
            model.signOutLocally()
        }
    }

    func testUnchangedMainAndThreadEditsReadThenWriteThenRead() async throws {
        for thread:Int64 in [0,900] {
            let model = try await setup(),original = try post(fields(100,thread:thread)),owner = begin(model,original)
            if thread != 0 { model.threadRoot = try post(fields(900));model.posts = [try post(fields(900))];model.replies = [original] }
            var current = fields(100,thread:thread),calls:[String] = []
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if request.method == "set" { current["message"] = request.decoded("message");current["update_at"] = 2000;request.reply([:]) }
                else { request.reply(["posts":[current]]) }
            }
            let result = await model.edit(original,text:"Edited exact text 😀",owner:owner)
            XCTAssertTrue(result);XCTAssertEqual(calls,["list","set","list"]);XCTAssertEqual(EditConflictProtocol.writes,1)
            XCTAssertEqual((thread == 0 ? model.posts : model.replies).first { $0.id == 100 }?.message,"Edited exact text 😀")
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
        }
    }
    func testOwnedEditorUsesCapturedOriginalEvenWhenRenderedPostAlreadyChanged() async throws {
        let model = try await setup(),original = try post(fields()),owner = begin(model,original)
        let changedFields = fields(message:"Remote change",revision:2000),changed = try post(changedFields)
        model.posts = [changed];model.draft = "Unsent composer"
        EditConflictProtocol.route = { $0.reply(["posts":[changedFields]]) }
        let result = await model.edit(changed,text:"Local edit from original",owner:owner)
        XCTAssertFalse(result);assertConflict(model);XCTAssertEqual(model.activeMessageEditor,owner)
        XCTAssertEqual(model.draft,"Unsent composer")
    }
    func testRevisionOnlyAndExactUnicodeWireChangesRefuseWrite() async throws {
        for remote in [fields(revision:2000),fields(message:"Original cafe\u{301} 😀")] {
            let model = try await setup(),original = try post(fields()),owner = begin(model,original)
            EditConflictProtocol.route = { $0.reply(["posts":[remote]]) }
            let result = await model.edit(original,text:"Local edit",owner:owner)
            XCTAssertFalse(result);assertConflict(model);XCTAssertEqual(model.activeMessageEditor,owner)
        }
    }
    func testContinuingFromAReviewedVersionRequiresAFreshSaveAndRejectsSubsequentChanges() async throws {
        for thread: Int64 in [0, 90] {
            let model = try await setup(), original = try post(fields(thread: thread))
            if thread != 0 { model.threadRoot = try post(fields(thread)); model.replies = [original] }
            let owner = begin(model, original)
            let session = try XCTUnwrap(model.messageEditorSession(owner: owner))
            var remote = fields(message: "Other client's edit", revision: 2000, thread: thread)
            var calls: [String] = []
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if request.method == "set" {
                    remote["message"] = request.decoded("message")
                    remote["update_at"] = 4000
                    request.reply([:])
                } else { request.reply(["posts": [remote]]) }
            }
            let stale = await model.edit(original, text: "My draft", owner: owner, session: session)
            XCTAssertFalse(stale)
            let review = try XCTUnwrap(model.reviewUpdatedMessage(owner: owner))
            XCTAssertEqual(model.reviewedMessageText(review), "Other client's edit")
            XCTAssertEqual(model.continueEdit(after: review), "Other client's edit")
            XCTAssertEqual(calls, ["list"])
            XCTAssertNil(model.error)
            XCTAssertNil(model.continueEdit(after: review))
            XCTAssertEqual(model.messageEditorSession(owner: owner), session)

            remote = fields(message: "Changed again", revision: 3000, thread: thread)
            let changedAgain = await model.edit(original, text: "My draft", owner: owner, session: session)
            XCTAssertFalse(changedAgain)
            XCTAssertEqual(calls, ["list", "list"])
            let latest = try XCTUnwrap(model.reviewUpdatedMessage(owner: owner))
            XCTAssertEqual(model.continueEdit(after: latest), "Changed again")
            let saved = await model.edit(original, text: "My draft", owner: owner, session: session)
            XCTAssertTrue(saved)
            XCTAssertEqual(calls, ["list", "list", "list", "set", "list"])
            XCTAssertEqual(remote["message"] as? String, "My draft")
        }
    }

    func testOpenReviewRejectsReplacedRevisionSessionAndLostPermission() async throws {
        let model = try await setup(), original = try post(fields()), owner = begin(model, original)
        model.posts = [try post(fields(message: "Remote café", revision: 2000))]
        let old = try XCTUnwrap(model.reviewUpdatedMessage(owner: owner))
        model.posts = [try post(fields(message: "Remote cafe\u{301}", revision: 2000))]
        XCTAssertNil(model.reviewedMessageText(old))
        XCTAssertNil(model.continueEdit(after: old))
        let exact = try XCTUnwrap(model.reviewUpdatedMessage(owner: owner))
        model.beginMessageEditing(owner: owner, post: original)
        XCTAssertNil(model.continueEdit(after: exact))
        let reopened = try XCTUnwrap(model.reviewUpdatedMessage(owner: owner))
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_edit_message": .bool(false)])))
        XCTAssertNil(model.reviewedMessageText(reopened))
        XCTAssertNil(model.continueEdit(after: reopened))
        XCTAssertEqual(EditConflictProtocol.writes, 0)
    }
    func testDeletedPreflightAndUnownedEditDuringActiveEditorRefuseWrite() async throws {
        let model = try await setup(),original = try post(fields()),owner = begin(model,original)
        var reads = 0
        EditConflictProtocol.route = { request in reads += 1;request.reply(["posts":[self.fields(deleted:3000)]]) }
        let unowned = await model.edit(original,text:"Unowned request")
        XCTAssertFalse(unowned);XCTAssertEqual(reads,0);XCTAssertEqual(EditConflictProtocol.writes,0)
        let deleted = await model.edit(original,text:"Local edit",owner:owner)
        XCTAssertFalse(deleted);XCTAssertEqual(EditConflictProtocol.writes,0)
    }
    func testVerifiedDeletionKeepsTheEditingRowUntilItsOwnerLeaves() async throws {
        for deleteAfterWrite in [false, true] {
            for thread in [Int64(0), 900] {
                let model = try await setup()
                let original = try post(fields(thread: thread)), owner = UUID()
                if thread == 0 { model.posts = [original] } else {
                    model.threadRoot = try post(fields(thread))
                    model.replies = [original]
                }
                model.beginMessageEditing(owner: owner, post: original)
                model.draft = "Independent conversation draft"
                var calls: [String] = []
                EditConflictProtocol.route = { request in
                    calls.append(request.method)
                    if request.method == "set" { request.reply([:]); return }
                    let deleted: Double = !deleteAfterWrite || calls.contains("set") ? 3000 : 0
                    request.reply(["posts": [self.fields(thread: thread, deleted: deleted)]])
                }
                let result = await model.edit(original, text: "Local text", owner: owner)
                XCTAssertFalse(result)
                XCTAssertTrue(model.editedMessageWasDeleted(owner: owner))
                XCTAssertFalse(model.editedMessageWasDeleted(owner: UUID()))
                XCTAssertFalse(model.canEditOrDeleteMessage(original))
                let second = await model.edit(original, text: "Local text", owner: owner)
                XCTAssertFalse(second)
                XCTAssertEqual(calls, deleteAfterWrite ? ["list", "set", "list"] : ["list"])
                model.endMessageEditing(owner: UUID())
                XCTAssertEqual((thread == 0 ? model.posts : model.replies).map(\.id), [original.id])
                model.endMessageEditing(owner: owner)
                XCTAssertTrue(model.timelinePosts(inThread: thread != 0).isEmpty)
                XCTAssertTrue((thread == 0 ? model.posts : model.replies).isEmpty)
                XCTAssertFalse(model.canEditOrDeleteMessage(original))
                XCTAssertEqual(model.draft, "Independent conversation draft")
            }
        }
    }

    func testLiveDeleteRetiresHistoryAndKeepsOnlyTheActiveReaderInOrder() async throws {
        for inThread in [false, true] {
            let model = try await setup()
            let thread: Int64 = inThread ? 900 : 0
            let earlier = try post(fields(80, thread: thread))
            let edited = try post(fields(100, thread: thread))
            let later = try post(fields(120, thread: thread))
            if inThread {
                model.threadRoot = try post(fields(thread))
                model.replies = [earlier, edited, later]
            } else {
                model.posts = [earlier, edited, later]
            }
            let owner = UUID()
            model.beginMessageEditing(owner: owner, post: edited)
            let event = ChatLiveEvent(name: "client.post.delete", payload: .object([
                "channel_id": .integer(23), "post_id": .integer(edited.id), "thread_id": .integer(thread)
            ]))
            model.handleLiveEvent(event)
            model.handleLiveEvent(event)
            XCTAssertTrue(model.editedMessageWasDeleted(owner: owner))
            XCTAssertEqual((inThread ? model.replies : model.posts).map(\.id), [80, 120])
            XCTAssertEqual(model.timelinePosts(inThread: inThread).map(\.id), [80, 100, 120])
            XCTAssertFalse(model.timelinePosts(inThread: !inThread).contains { $0.id == edited.id })
            XCTAssertFalse(model.canEditOrDeleteMessage(edited))
            let saved = await model.edit(edited, text: "Local draft", owner: owner)
            XCTAssertFalse(saved)
            XCTAssertEqual(EditConflictProtocol.writes, 0)
            model.endMessageEditing(owner: owner)
            XCTAssertEqual(model.timelinePosts(inThread: inThread).map(\.id), [80, 120])
        }
    }

    private func loseThread(_ model: NativeChatPreviewModel, id: Int64, text: String?) throws {
        let root = try post(fields(id))
        let reply = try post(fields(id + 1, thread: id))
        model.posts = [root]
        model.threadRoot = root
        model.replies = [reply]
        model.beginMessageEditing(owner: UUID(), post: reply) { text }
        let event = ChatLiveEvent(name: "client.post.delete", payload: .object([
            "channel_id": .integer(root.channel_id), "post_id": .integer(root.id)
        ]))
        model.handleLiveEvent(event)
        model.handleLiveEvent(event)
        XCTAssertNil(model.threadRoot)
        XCTAssertTrue(model.replies.isEmpty)
        XCTAssertNil(model.activeMessageEditor)
    }

    func testClosingDeletedThreadsRetainsEachChangedEditForExplicitCopyOrDiscard() async throws {
        let model = try await setup()
        model.draft = "Separate conversation draft"
        let local = "Local e\u{301} :smile: 😀\nSecond line"
        try loseThread(model, id: 800, text: nil)
        XCTAssertNil(model.recoveredThreadEdit)
        try loseThread(model, id: 810, text: local)
        let first = try XCTUnwrap(model.recoveredThreadEdit)
        try loseThread(model, id: 820, text: "Second edit")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Prior clipboard", forType: .string)
        model.selection = nil
        XCTAssertNil(model.recoveredThreadEdit)
        XCTAssertFalse(model.copyRecoveredThreadEdit(first.id, to: board))
        XCTAssertEqual(board.string(forType: .string), "Prior clipboard")
        model.selection = 23
        XCTAssertTrue(model.copyRecoveredThreadEdit(first.id, to: board))
        XCTAssertEqual(board.string(forType: .string).map { Data($0.utf8) }, Data(local.utf8))
        let second = try XCTUnwrap(model.recoveredThreadEdit)
        model.discardRecoveredThreadEdit(first.id)
        XCTAssertEqual(model.recoveredThreadEdit?.text, "Second edit")
        model.discardRecoveredThreadEdit(second.id)
        XCTAssertNil(model.recoveredThreadEdit)
        XCTAssertEqual(model.draft, "Separate conversation draft")
        XCTAssertEqual(EditConflictProtocol.writes, 0)
    }

    func testRecoveredThreadEditsOutliveAccessLossAndExpireOnSignOut() async throws {
        let model = try await setup()
        let channels = model.channels
        try loseThread(model, id: 900, text: "First private edit")
        XCTAssertNotNil(model.recoveredThreadEdit)
        model.channels = []
        XCTAssertEqual(model.recoveredThreadEdit?.text, "First private edit", "Offered to copy wherever the person is")
        XCTAssertNotNil(model.recoveredThreadEdit?.lostConversation)
        model.channels = channels
        XCTAssertNil(model.recoveredThreadEdit?.lostConversation)
        try loseThread(model, id: 910, text: "Second private edit")
        XCTAssertNotNil(model.recoveredThreadEdit)
        model.signOutLocally()
        model.channels = channels
        model.selection = 23
        XCTAssertNil(model.recoveredThreadEdit)
    }

    func testForeignTombstoneCannotRetireAnEditedMessage() async throws {
        let model = try await setup(), original = try post(fields()), owner = begin(model, original)
        EditConflictProtocol.route = { request in
            var other = self.fields(deleted: 3000)
            other["creator_id"] = 11
            request.reply(["posts": [other]])
        }
        let result = await model.edit(original, text: "My text", owner: owner)
        XCTAssertFalse(result)
        XCTAssertFalse(model.editedMessageWasDeleted(owner: owner))
        model.endMessageEditing(owner: owner)
        XCTAssertEqual(model.posts.map(\.id), [original.id])
        XCTAssertTrue(model.canEditOrDeleteMessage(original))
        XCTAssertEqual(EditConflictProtocol.writes, 0)
    }

    func testOwnerlessPathStillRequiresFreshOriginalBaseline() async throws {
        for changed in [false,true] {
            let model = try await setup(),original = try post(fields());model.posts = [original]
            var calls:[String] = []
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if request.method == "set" { request.reply([:]) }
                else {
                    let message = calls.contains("set") ? "Ownerless edited" : changed ? "Changed elsewhere" : "Original café 😀"
                    request.reply(["posts":[self.fields(message:message,revision:changed || calls.contains("set") ? 2000 : 1000)]])
                }
            }
            let result = await model.edit(original,text:"Ownerless edited")
            XCTAssertEqual(result,!changed)
            XCTAssertEqual(EditConflictProtocol.writes,changed ? 0 : 1)
            XCTAssertEqual(calls,changed ? ["list"] : ["list","set","list"])
        }
    }
    func testHeldPreflightRejectsEndRebeginDifferentOwnerAccountKeyAndAccessChanges() async throws {
        for mutation in 0..<6 {
            let model = try await setup(),original = try post(fields()),owner = begin(model,original)
            var held:EditConflictProtocol?;let began = expectation(description:"Held edit preflight \(mutation)")
            EditConflictProtocol.route = { request in held = request;began.fulfill() }
            let pending = Task { await model.edit(original,text:"Must not write",owner:owner) }
            await fulfillment(of:[began],timeout:2)
            switch mutation {
            case 0:model.endMessageEditing(owner:owner)
            case 1:model.endMessageEditing(owner:owner);model.beginMessageEditing(owner:owner,post:original)
            case 2:model.beginMessageEditing(owner:UUID(),post:original)
            case 3:model.signOutLocally()
            case 4:
                model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":23,"name":"Synthetic","type":"private","encrypted":false,"channel_key_enc":"changed-key","unread":0}"#.utf8))]
            default:model.channels = []
            }
            held?.reply(["posts":[fields()]]);let result = await pending.value
            XCTAssertFalse(result);XCTAssertEqual(EditConflictProtocol.writes,0,"Mutation \(mutation) must retire the preflight")
        }
    }
    func testPreflightFailureAndTaskCancellationNeverWriteAndKeepOwner() async throws {
        for cancel in [false,true] {
            let model = try await setup(),original = try post(fields()),owner = begin(model,original)
            var held:EditConflictProtocol?;let began = expectation(description:"Preflight starts")
            EditConflictProtocol.route = { request in held = request;began.fulfill() }
            let pending = Task { await model.edit(original,text:"Local edit",owner:owner) }
            await fulfillment(of:[began],timeout:2)
            if cancel { pending.cancel();held?.reply(["posts":[fields()]]) } else { held?.fail() }
            let result = await pending.value
            XCTAssertFalse(result);XCTAssertEqual(EditConflictProtocol.writes,0);XCTAssertEqual(model.activeMessageEditor,owner)
            XCTAssertTrue(model.pendingMessageActions.isEmpty)
        }
    }
    func testQueuedOldSessionCannotSaveIntoReopenedSameOwnerEditor() async throws {
        let model = try await setup(),original = try post(fields()),owner = begin(model,original)
        let oldSession = try XCTUnwrap(model.messageEditorSession(owner:owner))
        model.endMessageEditing(owner:owner);model.beginMessageEditing(owner:owner,post:original)
        let newSession = try XCTUnwrap(model.messageEditorSession(owner:owner))
        XCTAssertNotEqual(oldSession,newSession)
        var reads = 0
        EditConflictProtocol.route = { request in reads += 1;request.reply(["posts":[self.fields()]]) }
        let result = await model.edit(original,text:"Stale queued local text",owner:owner,session:oldSession)
        XCTAssertFalse(result);XCTAssertEqual(reads,0);XCTAssertEqual(EditConflictProtocol.writes,0)
        XCTAssertEqual(model.activeMessageEditor,owner);XCTAssertEqual(model.messageEditorSession(owner:owner),newSession)
        XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }
    func testDuplicateSaveWhilePreflightHeldDispatchesOnlyOnce() async throws {
        let model = try await setup(),original = try post(fields()),owner = begin(model,original)
        var held:EditConflictProtocol?;var lists = 0;let began = expectation(description:"First preflight held")
        EditConflictProtocol.route = { request in
            if request.method == "set" { request.reply([:]) }
            else { lists += 1;if lists == 1 { held = request;began.fulfill() } else { request.reply(["posts":[self.fields(message:"Edited",revision:2000)]]) } }
        }
        let first = Task { await model.edit(original,text:"Edited",owner:owner) }
        await fulfillment(of:[began],timeout:2)
        let second = await model.edit(original,text:"Duplicate",owner:owner)
        XCTAssertFalse(second);held?.reply(["posts":[fields()]]);let success = await first.value
        XCTAssertTrue(success);XCTAssertEqual(EditConflictProtocol.writes,1)
    }
    func testLostAcknowledgementChecksTheSavedBytesWithoutRepeatingTheEdit() async throws {
        let text = "One line\nCafé 🟣"
        let competing = "One line\nCafe\u{301} 🟣"
        for latest in [text, competing] {
            let model = try await setup(), original = try post(fields()), owner = begin(model, original)
            var calls: [String] = []
            var canonical = fields()
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if request.method == "set" {
                    canonical = self.fields(message: latest, revision: 2000)
                    request.fail()
                } else {
                    request.reply(["posts": [canonical]])
                }
            }
            let confirmed = await model.edit(original, text: text, owner: owner)
            let matches = latest.utf8.elementsEqual(text.utf8)
            XCTAssertEqual(confirmed, matches)
            XCTAssertEqual(model.error == nil, matches)
            XCTAssertEqual(calls, ["list", "set", "list"])
            XCTAssertEqual(EditConflictProtocol.writes, 1)
            let rendered = try XCTUnwrap(model.posts.first?.message)
            XCTAssertTrue(rendered.utf8.elementsEqual(latest.utf8))
            XCTAssertEqual(model.activeMessageEditor, owner)
        }
    }

    func testEditReadbackDistinguishesIncompleteHTTPResponseFromClientRejection() async throws {
        for status in [200, 408, 502, 403] {
            let model = try await setup(), original = try post(fields()), owner = begin(model, original)
            let text = "Intended edit"
            var calls: [String] = []
            EditConflictProtocol.route = { request in
                calls.append(request.method)
                if request.method == "set" { request.respond([:], status: status) }
                else if calls.count == 1 { request.reply(["posts": [self.fields()]]) }
                else { request.reply(["posts": [self.fields(message: text, revision: 2000)]]) }
            }
            let confirmed = await model.edit(original, text: text, owner: owner)
            XCTAssertEqual(confirmed, status != 403)
            XCTAssertEqual(calls, status == 403 ? ["list", "set"] : ["list", "set", "list"])
        }
    }

    func testExplicitServerRejectionDoesNotConfirmAMatchingBody() async throws {
        let model = try await setup(), original = try post(fields()), owner = begin(model, original)
        var calls: [String] = []
        EditConflictProtocol.route = { request in
            calls.append(request.method)
            if request.method == "set" { request.reject() }
            else { request.reply(["posts": [self.fields()]]) }
        }
        let confirmed = await model.edit(original, text: original.message, owner: owner)
        XCTAssertFalse(confirmed)
        XCTAssertEqual(calls, ["list", "set"])
        XCTAssertEqual(EditConflictProtocol.writes, 1)
        XCTAssertNotNil(model.error)
    }

    #if DEBUG
    func testReturnSavesAnInlineEditAndOuterWhitespaceAloneSavesNothing() async throws {
        _ = NSApplication.shared
        let suite = temporaryPreferences("native-edit-return-"), defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: NativeDesktopPreferences.returnSendsKey)
        func editors(_ view: NSView) -> [NativeComposerText.ComposerTextView] {
            ((view as? NativeComposerText.ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(editors)
        }
        for (typed, written) in [("\n\n", nil), (" revised\n", "Original café 😀 revised")] as [(String, String?)] {
            let model = try await setup(), original = try post(fields()), owner = begin(model, original)
            var sent: [String] = []
            EditConflictProtocol.route = { request in
                if request.method == "set" { sent.append(request.decoded("message")); request.reply([:]) }
                else { request.reply(["posts": [self.fields(message: sent.last ?? original.message, revision: sent.isEmpty ? 1000 : 2000)]]) }
            }
            let row = NativeMessageRow(post: original, model: model).fixtureEditor(.init(owner: owner, text: original.message))
            let host = NSHostingView(rootView: AnyView(row.defaultAppStorage(defaults)))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 300), styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { host.rootView = AnyView(EmptyView()); window.contentView = nil; window.close() }
            for _ in 0..<10 { try await Task.sleep(nanoseconds: 15_000_000); host.layoutSubtreeIfNeeded() }
            let editor = try XCTUnwrap(editors(host).first)
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            editor.insertText(typed, replacementRange: editor.selectedRange())
            editor.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
            for _ in 0..<100 where model.activeMessageEditor != nil { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertNil(model.activeMessageEditor)
            XCTAssertEqual(sent, written.map { [$0] } ?? [])
            model.signOutLocally()
        }
    }
    #endif

    func testEditTrimsOuterWhitespaceAndReportsWhyTheServerRefused() async throws {
        for (code, reason) in [(415, true), (404, true), (117, false)] {
            let model = try await setup(), original = try post(fields()), owner = begin(model, original)
            var sent: [String] = []
            EditConflictProtocol.route = { request in
                if request.method == "set" {
                    sent.append(request.decoded("message"))
                    request.respond(["success": false, "error": ["code": code]])
                } else { request.reply(["posts": [self.fields()]]) }
            }
            let saved = await model.edit(original, text: "\n Revised\n\n", owner: owner)
            XCTAssertFalse(saved)
            XCTAssertEqual(sent, ["Revised"])
            XCTAssertEqual(model.activeMessageEditor, owner)
            XCTAssertEqual(model.error == ChatAPIError.server(code).message() + " Your draft is kept.", reason)
            XCTAssertEqual(model.error?.contains("could not be confirmed") == true, !reason)
            model.signOutLocally()
        }
    }

    func testLostWriteReplyIsUncertainWithoutAutomaticReplay() async throws {
        let model = try await setup(),original = try post(fields()),owner = begin(model,original)
        EditConflictProtocol.route = { request in if request.method == "set" { request.fail() } else { request.reply(["posts":[self.fields()]]) } }
        let result = await model.edit(original,text:"Possibly accepted",owner:owner)
        XCTAssertFalse(result);XCTAssertEqual(EditConflictProtocol.writes,1);XCTAssertEqual(model.activeMessageEditor,owner)
        XCTAssertTrue(model.pendingMessageActions.isEmpty);XCTAssertNotNil(model.error)
    }
    func testClosingTheEditorClearsOnlyItsOwnWarning() async throws {
        let model = try await setup(), original = try post(fields()), owner = begin(model, original)
        EditConflictProtocol.route = { request in
            if request.method == "set" { request.fail() }
            else { request.reply(["posts": [self.fields()]]) }
        }
        let saved = await model.edit(original, text: "Unconfirmed edit", owner: owner)
        XCTAssertFalse(saved)
        let warning = try XCTUnwrap(model.error)
        model.endMessageEditing(owner: UUID())
        XCTAssertEqual(model.error, warning)
        model.endMessageEditing(owner: owner)
        XCTAssertNil(model.error)

        let next = begin(model, original)
        _ = await model.edit(original, text: "Another local draft", owner: next)
        model.error = "A newer connection warning"
        model.endMessageEditing(owner: next)
        XCTAssertEqual(model.error, "A newer connection warning")
    }

    func testAcknowledgedNoOpWriteDoesNotClaimConfirmedEditOrCloseOwner() async throws {
        let model = try await setup(),original = try post(fields()),owner = begin(model,original)
        let session = try XCTUnwrap(model.messageEditorSession(owner:owner))
        var reads = 0
        EditConflictProtocol.route = { request in
            if request.method == "set" { request.reply([:]) }
            else { reads += 1;request.reply(["posts":[self.fields()]]) }
        }
        let result = await model.edit(original,text:"Server did not apply this text",owner:owner,session:session)
        XCTAssertFalse(result);XCTAssertEqual(EditConflictProtocol.writes,1);XCTAssertEqual(reads,2)
        XCTAssertEqual(model.activeMessageEditor,owner);XCTAssertEqual(model.messageEditorSession(owner:owner),session)
        XCTAssertEqual(model.posts.first { $0.id == original.id }?.message,original.message)
        XCTAssertTrue(model.pendingMessageActions.isEmpty)
        let error = model.error?.lowercased() ?? ""
        XCTAssertTrue(error.contains("confirm") || error.contains("check"))
    }
    func testDelayedReadbackCannotRollbackNewerLiveCanonicalEdit() async throws {
        try await checkSupersededReadback(latestText: "Newer live canonical", shouldConfirm: false)
    }

    func testLiveEchoDuringConfirmationCanConfirmWithoutRepeatingTheWrite() async throws {
        try await checkSupersededReadback(latestText: "Our accepted edit", shouldConfirm: true)
    }

    private func checkSupersededReadback(latestText: String, shouldConfirm: Bool) async throws {
        let model = try await setup(), original = try post(fields()), owner = begin(model,original)
        var held: EditConflictProtocol?
        var reads = 0
        let began = expectation(description: "Edit readback held")
        EditConflictProtocol.route = { request in
            if request.method == "set" { request.reply([:]); return }
            reads += 1
            switch reads {
            case 1: request.reply(["posts":[self.fields()]])
            case 2: held = request; began.fulfill()
            default: request.reply(["posts":[self.fields(message:latestText,revision:4000)]])
            }
        }
        let pending = Task { await model.edit(original,text:"Our accepted edit",owner:owner) }
        await fulfillment(of:[began],timeout:2)
        model.handleLiveEvent(.init(name:"client.post.update",payload:.object(["channel_id":.integer(23),"post_id":.integer(100)])))
        for task in Array(model.eventTasks.values) { await task.value }
        held?.reply(["posts":[fields(message:"Our accepted edit",revision:2000)]])
        let confirmed = await pending.value
        XCTAssertEqual(confirmed,shouldConfirm)
        XCTAssertEqual(model.error == nil,shouldConfirm)
        XCTAssertEqual(model.activeMessageEditor,owner)
        XCTAssertEqual(model.posts.first { $0.id == 100 }?.message,latestText)
        XCTAssertEqual(reads,4)
        XCTAssertEqual(EditConflictProtocol.writes,1)
    }
}

private final class EditConflictProtocol:URLProtocol {
    static var activeHost: String?
    static var route:((EditConflictProtocol)->Void)?
    static var onSettings: ((EditConflictProtocol) -> Void)?
    static var writes = 0
    var method:String { form["method"] ?? "" }
    private var cached:[String:String]?
    private var form:[String:String] {
        if let cached { return cached }
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty,let stream = request.httpBodyStream {
            stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer,maxLength:buffer.count);if n <= 0 { break };bytes.append(contentsOf:buffer.prefix(n)) }
        }
        var parts = URLComponents();parts.percentEncodedQuery = String(decoding:bytes,as:UTF8.self)
        let value = Dictionary((parts.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{$1});cached = value;return value
    }
    func decoded(_ key:String)->String { (try? JSONDecoder().decode(String.self,from:Data((form[key] ?? "").utf8))) ?? "" }
    override class func canInit(with request:URLRequest)->Bool { true }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        guard let host = request.url?.host, host == Self.activeHost else { fail();return }
        let api = request.url!.lastPathComponent
        if api == "SYNO.Chat.Post",Self.route != nil {
            if method == "set" { Self.writes += 1 }
            Self.route?(self);return
        }
        switch api {
        case "SYNO.API.Info":
            reply(Dictionary(uniqueKeysWithValues:["SYNO.Chat.User","SYNO.Chat.Channel","SYNO.Chat.Misc","SYNO.Chat.Post","SYNO.Chat.Channel.Member","SYNO.Chat.Admin.Setting"].map { ($0,["path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"] as [String:Any]) }))
        case "SYNO.Chat.User":reply(["users":[["user_id":10,"username":"synthetic","nickname":"Synthetic","type":"human","human_type":"dsm"]]])
        case "SYNO.Chat.Channel":reply(["channels":[["channel_id":23,"name":"Synthetic","type":"private","encrypted":false,"unread":0]]])
        case "SYNO.Chat.Admin.Setting" where Self.onSettings != nil: Self.onSettings?(self)
        case "SYNO.Chat.Admin.Setting":reply(["allow_edit_message": true, "allow_edit_message_time_within_min": 0])
        case "SYNO.Chat.Misc":reply(["acls":[]])
        case "SYNO.Chat.Channel.Member":reply(["user_ids":[10]])
        case "SYNO.Chat.Post":reply(["posts":[]])
        default:reply([:]) // Missing live config intentionally prevents a socket.
        }
    }
    func fail() { client?.urlProtocol(self,didFailWithError:URLError(.networkConnectionLost)) }
    func reject() { respond(["success": false, "error": ["code": 407]]) }
    func reply(_ data:[String:Any]) { respond(["success":true,"data":data]) }
    func respond(_ envelope: [String: Any], status: Int = 200) {
        let bytes = try! JSONSerialization.data(withJSONObject: envelope)
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:bytes);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
