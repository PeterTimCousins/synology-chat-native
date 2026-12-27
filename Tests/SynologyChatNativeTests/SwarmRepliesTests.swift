import XCTest
@testable import SynologyChatNative

/// What the person is told after an answer that was refused, never sent, lost, or overtaken by something else.
@MainActor final class SwarmRepliesTests: XCTestCase {
    private let server = SessionTestServer()
    private let reaction = ChatReactionKind.allCases[0]
    private let unchanged = "Nothing was changed. Check the connection and try again."

    override func setUp() { super.setUp(); LossyProtocol.reset() }
    override func tearDown() { LossyProtocol.reset(); super.tearDown() }

    // MARK: Fixture

    private func row(_ id: Int, _ change: (inout [String: Any]) -> Void) {
        for (channel, rows) in server.posts {
            guard let index = rows.firstIndex(where: { $0["post_id"] as? Int == id }) else { continue }
            var row = rows[index]; change(&row); server.posts[channel]?[index] = row
        }
    }
    /// Changes the server's message the way each request asks for.
    private func apply(_ call: String, _ fields: [String: String]) {
        let id = Int(fields["post_id"] ?? "") ?? 0
        func value(_ key: String) -> Any? { fields[key].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) } }
        switch call {
        case "SYNO.Chat.Post.set": row(id) { $0["message"] = value("message"); $0["update_at"] = ($0["update_at"] as? Int ?? 0) + 5000 }
        case "SYNO.Chat.Post.delete": row(id) { $0["delete_at"] = 9000 }
        case "SYNO.Chat.Post.star": row(id) { $0["is_star"] = true }
        case "SYNO.Chat.Post.Vote.vote":
            let ids = value("choice_ids") as? [String] ?? []
            row(id) { row in
                var props = row["props"] as! [String: Any], vote = props["vote"] as! [String: Any]
                vote["choices"] = (vote["choices"] as! [[String: Any]]).map { choice in
                    let chosen = ids.contains(choice["id"] as! String)
                    return choice.merging(["count": chosen ? 1 : 0, "voters": chosen ? [10] : [Int]()]) { $1 }
                }
                props["vote"] = vote; row["props"] = props
            }
        case "SYNO.Chat.Post.Snippet.set":
            let text = value("snippet") as? String ?? ""
            LossyProtocol.raw["SYNO.Chat.Post.Snippet.get"] = Data(text.utf8)
            row(id) {
                $0["message"] = value("message"); $0["update_at"] = 9000
                $0["file_props"] = Self.snippet(text, name: value("file_name") as? String ?? "")
            }
        default: break
        }
    }
    private static func snippet(_ text: String, name: String) -> [String: Any] {
        ["name": name, "size": text.utf8.count, "is_image": false, "is_snippet": true, "snippet_lines": 1, "snippet_preview": text, "snippet_preview_more": false]
    }
    private func model() async throws -> NativeChatPreviewModel {
        let poll: [String: Any] = ["post_id": 710, "channel_id": 24, "creator_id": 10, "type": "vote", "message": "Lunch?", "create_at": 710, "update_at": 0,
            "props": ["vote": ["state": "open", "options": ["multiple": false, "anonymous": false, "add_option": true, "expire_at": 0] as [String: Any],
                               "choices": [["id": "a", "text": "Soup", "count": 0, "voters": [Int]()], ["id": "b", "text": "Salad", "count": 0, "voters": [Int]()]]] as [String: Any]]]
        let snippet: [String: Any] = ["post_id": 720, "channel_id": 24, "creator_id": 10, "type": "file", "message": "Notes", "create_at": 720, "file_props": Self.snippet("one", name: "notes.txt")]
        LossyProtocol.raw["SYNO.Chat.Post.Snippet.get"] = Data("one".utf8)
        server.posts = [24: [SessionTestServer.post(700, in: 24), poll, snippet], 23: [SessionTestServer.post(600, in: 23)]]
        server.members = [23: [10], 24: [10], 25: [10]]
        server.extraAPIs = ["SYNO.Chat.Admin.Setting", "SYNO.Chat.Post.Vote", "SYNO.Chat.Post.Snippet", "SYNO.Chat.Post.Reaction", "SYNO.Chat.Webhook.Slash",
                            "SYNO.Chat.User.Preference", "SYNO.Cal.Cal", "SYNO.Cal.Sharing", "SYNO.Cal.Setting", "SYNO.Cal.Todo"]
        server.respond = { [unowned self] call, fields in
            switch call {
            case "SYNO.Chat.Admin.Setting.get": return ["allow_edit_message": true, "allow_edit_message_time_within_min": 0, "file_size_limit": 0, "hide_post_url_preview": false]
            case "SYNO.Chat.Post.list":
                guard fields["prev_count"] == "0", fields["next_count"] == "0", let id = fields["post_id"] else { return nil }
                return ["posts": self.server.posts.values.joined().filter { "\($0["post_id"]!)" == id }]
            case "SYNO.Chat.Post.Vote.get_choices":
                let props = self.server.posts[24]?.first { $0["post_id"] as? Int == 710 }?["props"] as? [String: Any]
                return ["choices": (props?["vote"] as? [String: Any])?["choices"] ?? []]
            case "SYNO.Chat.Post.create":
                let text = (try? JSONDecoder().decode(String.self, from: Data((fields["message"] ?? "").utf8))) ?? ""
                return SessionTestServer.post(900, in: Int(fields["channel_id"] ?? "") ?? 0).merging(["message": text]) { $1 }
            case "SYNO.Chat.User.Preference.get": return ["preferences": ["calendar_enable": true]]
            case "SYNO.Cal.Cal.list", "SYNO.Cal.Cal.get":
                let list: [String: Any] = ["cal_id": "own", "original_cal_id": "original", "cal_displayname": "Tasks", "original_ug_name": "synthetic", "cal_privilege": "RW",
                                           "cal_type": "todo", "cal_public_sharing_id": "", "is_hidden_in_list": false]
                return call.hasSuffix("list") ? ["list": [list]] : list
            case "SYNO.Cal.Sharing.get", "SYNO.Cal.Sharing.list": return ["own": ["DSM_USER": [String](), "DSM_GROUP": [String]()]]
            case "SYNO.Cal.Setting.get": return ["time_zone": "Europe/London"]
            case "SYNO.Cal.Todo.create": return ["evt_id": 541]
            case "SYNO.Chat.Post.set", "SYNO.Chat.Post.delete", "SYNO.Chat.Post.star", "SYNO.Chat.Post.Vote.vote", "SYNO.Chat.Post.Snippet.set":
                self.apply(call, fields); return [:]
            default: return nil
            }
        }
        SessionTestProtocol.server = server
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [LossyProtocol.self]
            return URLSession(configuration: config)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-replies-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            try ChatAPIClient(session: session, network: network(), makeAttachmentNetwork: network)
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in
                let socket = SessionTestSocket(greeting: nil); self.server.sockets.append(socket); return socket
            })
        }, forwardJournal: .init(directory: folder.appendingPathComponent("forwards")), pollCreationJournal: .init(directory: folder.appendingPathComponent("polls")),
           calendarCreationJournal: .init(directory: folder.appendingPathComponent("calendar")), notificationDefaults: nil)
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 24
        model.loadSelection(); await model.historyTask?.value
        try await server.wait("settings") { model.posts.first { $0.id == 700 }.map(model.canEditOrDeleteMessage) == true }
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func post(_ id: Int64, _ model: NativeChatPreviewModel) throws -> ChatPost { try XCTUnwrap(model.posts.first { $0.id == id }) }
    private func writes(_ call: String) -> Int { LossyProtocol.calls.filter { $0 == call }.count }
    private func show(_ channel: Int64, _ model: NativeChatPreviewModel) { model.selection = channel; model.loadSelection() }
    /// The server carries out the request, but its answer never arrives.
    private func loseAnswer(to call: String, applied: Bool = true) {
        LossyProtocol.lost = [call]
        if applied { LossyProtocol.hook = { [unowned self] made, fields in if made == call { self.apply(made, fields) } } }
    }
    private func offline(at call: String) {
        LossyProtocol.hook = { [unowned self] made, _ in if made == call { self.server.unreachable = true } }
    }
    private func online() { server.unreachable = false; server.refusals = [:]; LossyProtocol.lost = []; LossyProtocol.hook = nil }

    // MARK: Edits

    func testAnEditThatArrivedAlthoughItsAnswerWasLostIsNotAConflict() async throws {
        let model = try await model(), target = try post(700, model), owner = UUID()
        model.beginMessageEditing(owner: owner, post: target)
        LossyProtocol.lost = ["SYNO.Chat.Post.set"]
        LossyProtocol.hook = { [unowned self] call, fields in
            guard call == "SYNO.Chat.Post.set" else { return }
            self.apply(call, fields); LossyProtocol.lost.insert("SYNO.Chat.Post.list")
        }
        let first = await model.edit(target, text: "Corrected", owner: owner)
        XCTAssertFalse(first)
        XCTAssertEqual(model.error, "The edit could not be confirmed. Your draft is kept. Check the message before saving again.")
        online()
        let second = await model.edit(target, text: "Corrected", owner: owner)
        XCTAssertTrue(second, model.error ?? "")
        XCTAssertEqual(writes("SYNO.Chat.Post.set"), 1, "The text was already there")
        XCTAssertEqual(try post(700, model).message, "Corrected")
    }
    func testAnotherTextCanBeSavedAfterALostEditButNotOverSomebodyElsesChange() async throws {
        let model = try await model(), target = try post(700, model), owner = UUID()
        model.beginMessageEditing(owner: owner, post: target)
        LossyProtocol.lost = ["SYNO.Chat.Post.set"]
        LossyProtocol.hook = { [unowned self] call, fields in
            guard call == "SYNO.Chat.Post.set" else { return }
            self.apply(call, fields); LossyProtocol.lost.insert("SYNO.Chat.Post.list")
        }
        _ = await model.edit(target, text: "First", owner: owner)
        online()
        row(700) { $0["message"] = "Somebody else"; $0["update_at"] = 8000 }
        let blocked = await model.edit(target, text: "Second", owner: owner)
        XCTAssertFalse(blocked)
        XCTAssertEqual(model.error, "This message changed since you started editing. Your draft is kept.")
        row(700) { $0["message"] = "First"; $0["update_at"] = 9000 }
        let saved = await model.edit(target, text: "Second", owner: owner)
        XCTAssertTrue(saved, model.error ?? "")
        XCTAssertEqual(writes("SYNO.Chat.Post.set"), 2)
    }
    func testAnEditIsConfirmedAlthoughLiveUpdatesStoppedMeanwhile() async throws {
        let model = try await model(), target = try post(700, model), owner = UUID()
        model.beginMessageEditing(owner: owner, post: target)
        LossyProtocol.hook = { call, _ in if call == "SYNO.Chat.Post.set" { model.liveStatus = .connecting } }
        let saved = await model.edit(target, text: "Corrected", owner: owner)
        XCTAssertTrue(saved, model.error ?? "")
    }
    func testAnEditThatNeverLeftSaysThatNothingChanged() async throws {
        let model = try await model(), target = try post(700, model), owner = UUID()
        model.beginMessageEditing(owner: owner, post: target)
        offline(at: "SYNO.Chat.Post.set")
        let saved = await model.edit(target, text: "Corrected", owner: owner)
        XCTAssertFalse(saved)
        XCTAssertEqual(model.error, "Could not check the latest version of this message. Nothing was changed. Your draft is kept.")
    }

    // MARK: Deletions

    func testAConfirmedDeletionContinuesInAnotherConversation() async throws {
        let model = try await model(), review = try XCTUnwrap(model.reviewMessageDeletion(try post(700, model), inThread: false))
        LossyProtocol.hook = { [unowned self] call, fields in
            guard call == "SYNO.Chat.Post.list", fields["post_id"] == "700" else { return }
            LossyProtocol.hook = nil; self.show(23, model)
        }
        await model.delete(review, includingReplies: false)
        XCTAssertEqual(writes("SYNO.Chat.Post.delete"), 1)
        XCTAssertTrue(model.deletedPostIDs.contains(700))
        XCTAssertTrue(model.sessionNotices.isEmpty)
    }
    func testADeletionThatFailsAfterLeavingTheConversationIsReportedThere() async throws {
        for (code, text) in [(105, "Your account does not have permission to do this."), (117, "Deletion could not be confirmed. Refresh the conversation before trying again.")] {
            let model = try await model(), review = try XCTUnwrap(model.reviewMessageDeletion(try post(700, model), inThread: false))
            server.refusals["SYNO.Chat.Post.delete"] = code
            LossyProtocol.hook = { [unowned self] call, _ in
                guard call == "SYNO.Chat.Post.delete" else { return }
                LossyProtocol.hook = nil; self.show(23, model)
            }
            await model.delete(review, includingReplies: false)
            let notice = try XCTUnwrap(model.sessionNotices.first { $0.kind == .delivery })
            XCTAssertEqual(notice.leadsToChannelID, 24)
            XCTAssertTrue(notice.text.hasPrefix("Channel 24: "), notice.text)
            if code == 117 { XCTAssertTrue(notice.text.hasSuffix(text), notice.text) } else { XCTAssertFalse(notice.text.contains("confirmed"), notice.text) }
            XCTAssertFalse(model.deletedPostIDs.contains(700))
            online(); model.signOutLocally()
        }
    }
    func testADeletionWhoseAnswerWasLostIsSettledByReading() async throws {
        let model = try await model(), review = try XCTUnwrap(model.reviewMessageDeletion(try post(700, model), inThread: false))
        loseAnswer(to: "SYNO.Chat.Post.delete")
        await model.delete(review, includingReplies: false)
        XCTAssertTrue(model.deletedPostIDs.contains(700)); XCTAssertNil(model.error)
        XCTAssertEqual(writes("SYNO.Chat.Post.delete"), 1)
    }

    // MARK: Polls

    func testAVoteTellsRefusedUnsentAndLostApart() async throws {
        let model = try await model(), poll = try post(710, model), vote = "SYNO.Chat.Post.Vote.vote"
        func failure() async -> String {
            do { _ = try await model.updatePoll(poll, action: .vote(["a"])); return "" } catch { return error.localizedDescription }
        }
        server.refusals[vote] = 105
        let refused = await failure()
        XCTAssertFalse(refused.isEmpty); XCTAssertFalse(refused.contains("confirm"), refused)
        online(); offline(at: vote)
        let unsent = await failure()
        XCTAssertEqual(unsent, "The poll was not changed. Try again.")
        online(); server.refusals[vote] = 117
        let unknown = await failure()
        XCTAssertFalse(unknown.isEmpty); XCTAssertNotEqual(unknown, "The poll was not changed. Try again.")
        online(); let before = writes(vote); loseAnswer(to: vote)
        let saved = try await model.updatePoll(poll, action: .vote(["a"]))
        XCTAssertEqual(saved.poll.selected(by: 10), ["a"])
        XCTAssertEqual(writes(vote), before + 1, "A lost answer is settled by reading, not by voting again")
    }
    func testAVoteSurvivesAReconnectDuringItsConfirmation() async throws {
        let model = try await model(), poll = try post(710, model)
        LossyProtocol.hook = { call, _ in
            guard call == "SYNO.Chat.Post.Vote.vote" else { return }
            LossyProtocol.hook = nil; model.loadSelection(preservingThread: true, preservingViewport: true)
        }
        let saved = try await model.updatePoll(poll, action: .vote(["b"]))
        XCTAssertEqual(saved.poll.selected(by: 10), ["b"])
        XCTAssertEqual(writes("SYNO.Chat.Post.Vote.vote"), 1)
    }
    func testAPollThatNeverLeftDoesNotBlockTheNextOne() async throws {
        let model = try await model(), create = "SYNO.Chat.Post.Vote.create"
        var draft = ChatPollDraft(); draft.question = "Where?"; draft.choices = [.init(text: "Here"), .init(text: "There")]
        offline(at: create)
        do { _ = try await model.createPoll(draft); XCTFail("Reported success") } catch {
            XCTAssertEqual((error as? ChatPollCreationFailure)?.knownUnsent, true, "\(error)")
        }
        XCTAssertTrue(model.pendingPollCreations.isEmpty)
        online(); LossyProtocol.lost = [create]
        do { _ = try await model.createPoll(draft); XCTFail("Reported success") } catch { }
        XCTAssertNotNil(model.pendingPollCreations[24], "A lost answer still blocks a repeat")
        do { _ = try await model.createPoll(draft); XCTFail("Reported success") } catch { }
        XCTAssertEqual(writes(create), 2)
    }

    // MARK: Snippets

    func testOnlyASnippetWithoutAKnownResultNeedsACheck() async throws {
        let model = try await model(), upload = "SYNO.Chat.Post."
        let draft = NativeSnippetDraft(filename: "notes.txt", caption: "", content: "one")
        func unsent() async -> Bool {
            do { _ = try await model.createSnippet(draft, inThread: false); XCTFail("Reported success"); return false }
            catch { return NativeSnippetComposer.certainlyNotSent(error) }
        }
        server.refusals[upload] = 105
        var result = await unsent(); XCTAssertTrue(result, "Refused")
        online(); offline(at: upload)
        result = await unsent(); XCTAssertTrue(result, "Never left")
        online(); LossyProtocol.lost = [upload]
        result = await unsent(); XCTAssertFalse(result, "Lost")
        online(); server.refusals[upload] = 117
        result = await unsent(); XCTAssertFalse(result, "Unclear refusal")
        online(); model.liveStatus = .connecting
        result = await unsent(); XCTAssertTrue(result, "Stopped before the upload")
    }
    func testASnippetEditIsSettledWithoutSendingItAgain() async throws {
        let model = try await model(), target = try post(720, model), set = "SYNO.Chat.Post.Snippet.set"
        let review = try await model.snippetSnapshot(target).review
        let draft = NativeSnippetDraft(filename: "notes.txt", caption: "Notes", content: "two")
        offline(at: set)
        do { try await model.editSnippet(target, draft: draft, review: review); XCTFail("Reported success") }
        catch { XCTAssertNil(error as? ChatSnippetEditFailure, "Nothing was sent, so nothing needs a check") }
        online()
        // Unknown, and not saved.
        LossyProtocol.lost = [set]
        do { try await model.editSnippet(target, draft: draft, review: review); XCTFail("Reported success") }
        catch { XCTAssertEqual((error as? ChatSnippetEditFailure)?.uncertain, true) }
        online()
        let again = try await model.checkSnippetEdit(target, draft: draft, review: review)
        XCTAssertEqual(again?.contentDigest, review.contentDigest, "It is as it was, so it can be saved again")
        // Unknown, but saved.
        loseAnswer(to: set)
        try await model.editSnippet(target, draft: draft, review: review)
        online()
        let settled = try await model.checkSnippetEdit(try post(720, model), draft: draft, review: review)
        XCTAssertNil(settled)
        XCTAssertEqual(writes(set), 3)
    }

    // MARK: Forwards

    func testAForwardLocksOnlyWhatMayHaveArrived() async throws {
        server.channels.append(SessionTestServer.channel(25))
        let model = try await model(), source = try post(700, model), forward = "SYNO.Chat.Post.forward"
        for (targets, prepare, locked) in [([23], { self.server.refusals[forward] = 105 }, false), ([23, 25], { self.offline(at: forward) }, false),
                                           ([23, 25], { self.server.refusals[forward] = 105 }, true)] as [([Int64], () -> Void, Bool)] {
            prepare()
            do { _ = try await model.forwardMessage(source, to: targets); XCTFail("Reported success") } catch { }
            XCTAssertEqual(!model.pendingForwards.isEmpty, locked, "\(targets)")
            online()
        }
        XCTAssertEqual(writes(forward), 3)
    }
    func testAStoppedForwardAlwaysSaysSo() {
        XCTAssertEqual(NativeForwardMessageView.stoppedMessage(byPerson: true, startsConversation: false), "Stopped. No message was forwarded.")
        XCTAssertTrue(NativeForwardMessageView.stoppedMessage(byPerson: false, startsConversation: true).hasSuffix("A new conversation may have been created."))
    }

    // MARK: Texts that start with a slash

    func testAPathIsSentWithoutLookingForACommand() async throws {
        let model = try await model()
        let reads = writes("SYNO.Chat.User.list")
        model.draft = "/usr/local/bin is full"
        model.submitMessage()
        XCTAssertEqual(model.draft, "", "It leaves the composer at once, like any other text")
        try await server.wait("sent") { self.writes("SYNO.Chat.Post.create") == 1 }
        XCTAssertEqual(writes("SYNO.Chat.User.list"), reads)
    }
    func testAnUncheckedTextIsReportedAfterLeavingTheConversation() async throws {
        let model = try await model()
        model.draft = "/unknown word"
        LossyProtocol.hook = { [unowned self] _, _ in LossyProtocol.hook = nil; self.show(23, model) }
        await model.send()
        XCTAssertEqual(writes("SYNO.Chat.Post.create"), 0)
        let notice = try XCTUnwrap(model.sessionNotices.first { $0.kind == .delivery })
        XCTAssertEqual(notice.text, "Channel 24: Your message was not sent. Your draft is kept.")
        XCTAssertEqual(notice.leadsToChannelID, 24)
        model.selection = 24
        XCTAssertEqual(model.draft, "/unknown word")
    }

    // MARK: Calendar

    func testATaskWhoseCheckIsRefusedIsNotForgotten() async throws {
        let model = try await model(), source = try post(700, model), create = "SYNO.Cal.Todo.create"
        func attempt() async throws {
            let options = try await model.loadCalendarTaskOptions(for: source)
            let draft = ChatCalendarTaskDraft(listID: "own", title: "Review plans", timeZoneID: options.timeZoneID)
            do { _ = try await model.createCalendarTask(draft, post: source, snapshot: options); XCTFail("Reported success") } catch { }
        }
        server.refusals[create] = 105; try await attempt()
        XCTAssertNil(model.pendingCalendarCreation(for: source), "Refused")
        online(); offline(at: create); try await attempt()
        XCTAssertNil(model.pendingCalendarCreation(for: source), "Never left")
        online(); server.refusals["SYNO.Cal.Todo.get"] = 105; try await attempt()
        XCTAssertNotNil(model.pendingCalendarCreation(for: source), "The task was created; only reading it back was refused")
        XCTAssertEqual(writes(create), 3)
    }

    // MARK: Reactions, pins, saves and texts

    func testSmallChangesThatNeverLeftSayThatNothingChanged() async throws {
        let model = try await model(), target = try post(700, model)
        offline(at: "SYNO.Chat.Post.star")
        let saved = await model.setBookmark(target, enabled: true)
        XCTAssertFalse(saved); XCTAssertEqual(model.error, unchanged)
        online(); offline(at: "SYNO.Chat.Post.pin")
        let pinned = await model.setPinned(target, enabled: true)
        XCTAssertFalse(pinned); XCTAssertEqual(model.error, unchanged)
        online(); offline(at: "SYNO.Chat.Post.Reaction.set")
        await model.toggleReaction(target, kind: reaction)
        XCTAssertEqual(model.error, unchanged)
        online(); server.refusals["SYNO.Chat.Post.Reaction.set"] = 117
        await model.toggleReaction(target, kind: reaction)
        XCTAssertEqual(model.error, "Could not confirm this reaction. Refresh the message to see whether it was changed.")
    }
    func testAReactionWithoutAConnectionIsNotSilent() async throws {
        let model = try await model(), target = try post(700, model)
        model.liveStatus = .connecting
        await model.toggleReaction(target, kind: reaction)
        XCTAssertTrue(model.sessionNotices.contains { $0.text.hasSuffix("Your reaction was not changed because the connection was interrupted. Try again when you are connected.") })
        XCTAssertEqual(writes("SYNO.Chat.Post.Reaction.set"), 0)
    }
    func testATextThatNeverLeftNeedsNoCheck() async throws {
        let model = try await model()
        model.draft = "Hello"; offline(at: "SYNO.Chat.Post.create")
        await model.send()
        XCTAssertEqual(model.error, "Your message was not sent. Your draft is kept.")
        XCTAssertEqual(model.draft, "Hello"); XCTAssertFalse(model.needsDeliveryCheck)
        online(); LossyProtocol.lost = ["SYNO.Chat.Post.create"]
        await model.send()
        XCTAssertEqual(model.draft, "Hello"); XCTAssertTrue(model.needsDeliveryCheck, "A lost answer still needs one")
    }
}

/// Passes requests on to the synthetic server, and can lose an answer after the request was carried out.
private final class LossyProtocol: URLProtocol {
    @MainActor static var lost: Set<String> = []
    @MainActor static var hook: ((_ call: String, _ fields: [String: String]) -> Void)?
    @MainActor static var raw: [String: Data] = [:]
    @MainActor static var calls: [String] = []
    @MainActor static func reset() { lost = []; hook = nil; raw = [:]; calls = [] }
    private static let inner: URLSession = {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SessionTestProtocol.self]
        return URLSession(configuration: config)
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        var query = URLComponents()
        if request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/") != true { query.percentEncodedQuery = String(decoding: body, as: UTF8.self) }
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        let call = request.url!.lastPathComponent + "." + (fields["method"] ?? "")
        DispatchQueue.main.async { MainActor.assumeIsolated { self.pass(call, fields, body) } }
    }
    @MainActor private func pass(_ call: String, _ fields: [String: String], _ body: Data) {
        Self.calls.append(call)
        let loses = Self.lost.contains(call)
        Self.hook?(call, fields)
        if loses { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
        if let data = Self.raw[call] {
            answer(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!, data); return
        }
        var copy = URLRequest(url: request.url!)
        copy.httpMethod = "POST"; copy.httpBody = body
        copy.setValue(request.value(forHTTPHeaderField: "Content-Type"), forHTTPHeaderField: "Content-Type")
        Self.inner.dataTask(with: copy) { data, response, error in
            if let response, let data { self.answer(response, data) } else { self.client?.urlProtocol(self, didFailWithError: error ?? URLError(.unknown)) }
        }.resume()
    }
    private func answer(_ response: URLResponse, _ data: Data) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
