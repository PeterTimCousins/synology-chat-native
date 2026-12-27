import XCTest
@testable import SynologyChatNative

/// How long the person is told about something that went wrong, and what a saved warning still allows.
@MainActor final class ReviewRepliesTests: XCTestCase {
    private let server = SessionTestServer()
    private let create = "SYNO.Chat.Post.create"

    // MARK: Fixture

    private func start(open channel: Int64 = 23, draftStore: NativeDraftStore? = nil) async throws -> NativeChatPreviewModel {
        let model = server.model(draftStore: draftStore)
        try await connect(model, open: channel)
        return model
    }
    private func connect(_ model: NativeChatPreviewModel, open channel: Int64) async throws {
        server.extraAPIs += ["SYNO.Chat.Post.Subscribe", "SYNO.Chat.Admin.Setting", "SYNO.Chat.Post.Reaction", "SYNO.Chat.Channel.Anonymous", "SYNO.Chat.Post.Snippet"]
        for call in ["SYNO.Chat.Channel.view", "SYNO.Chat.Post.Subscribe.view", "SYNO.Chat.Channel.enter", "SYNO.Chat.Channel.leave"] where server.answers[call] == nil {
            server.answers[call] = { _ in [:] }
        }
        server.answers["SYNO.Chat.Admin.Setting.get"] = { _ in ["allow_edit_message": true, "allow_edit_message_time_within_min": 0, "file_size_limit": 0, "hide_post_url_preview": false, "allow_drive_upload": true] }
        let list = server.answers["SYNO.Chat.Post.list"]
        server.answers["SYNO.Chat.Post.list"] = { [unowned self] fields in
            guard fields["prev_count"] == "0", fields["next_count"] == "0", let id = fields["post_id"] else { return list?(fields) }
            return ["posts": self.server.posts.values.joined().filter { "\($0["post_id"]!)" == id }]
        }
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        await show(channel, model)
    }
    private func show(_ channel: Int64, _ model: NativeChatPreviewModel) async {
        model.selection = channel; model.loadSelection(); await model.historyTask?.value
    }
    /// Every message that is sent now arrives.
    private func deliver() {
        server.refusals[create] = nil
        var next = 900
        server.answers[create] = { fields in
            next += 1
            let text = (try? JSONDecoder().decode(String.self, from: Data((fields["message"] ?? "").utf8))) ?? ""
            return SessionTestServer.post(next, in: Int(fields["channel_id"] ?? "") ?? 0, thread: Int(fields["thread_id"] ?? "") ?? 0).merging(["message": text]) { $1 }
        }
    }
    private func destination(_ model: NativeChatPreviewModel, channel: Int, post: Int = 7, thread: Int? = nil, encrypted: Bool = false) throws -> ChatNotificationDestination {
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        return try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": String(channel), "nativePostID": String(post),
                                                                    "nativeThreadID": thread.map(String.init) ?? "", "nativeEncrypted": encrypted ? "1" : "0"]))
    }
    private func change(_ id: Int, _ edit: (inout [String: Any]) -> Void) {
        for (channel, rows) in server.posts {
            guard let index = rows.firstIndex(where: { $0["post_id"] as? Int == id }) else { continue }
            var row = rows[index]; edit(&row); server.posts[channel]?[index] = row
        }
    }
    private func decoded(_ text: String?) -> String { (try? JSONDecoder().decode(String.self, from: Data((text ?? "").utf8))) ?? "" }
    private func texts(_ model: NativeChatPreviewModel) -> Set<String> { Set(model.sessionNotices.map(\.text)) }

    // MARK: How long a notice stays

    func testANoticeEndsOnlyWithItsOwnMessage() async throws {
        server.posts = [23: [SessionTestServer.post(7, in: 23)]]
        let model = try await start()
        server.refusals[create] = 117
        var held = true
        server.holds = { [create] call, _ in held && call == create }
        model.draft = "First"; model.submitMessage()
        try await server.wait("sending") { model.pendingMessages.first?.attempt != nil }
        // The held request also keeps other reads waiting.
        model.selection = 24; held = false
        try await server.wait("failed") { !model.sending }
        let lost = "Channel 23: Delivery could not be confirmed. Your draft is kept. Check recent messages before sending it again."
        XCTAssertEqual(texts(model), [lost])
        // Other failures in the same conversation, one of them without anything that could settle it.
        model.reportOutcome("Deletion could not be confirmed.", in: 23, about: .deletion(7))
        model.reportOutcome("Another deletion could not be confirmed.", in: 23, about: .deletion(8))
        model.showNotice(.init(kind: .delivery, text: "A sticker could not be confirmed.", leadsToChannelID: 23))
        let others: Set = ["Channel 23: Deletion could not be confirmed.", "Channel 23: Another deletion could not be confirmed.", "A sticker could not be confirmed."]
        XCTAssertEqual(texts(model), others.union([lost]), "One failure does not hide another")
        // Replies written in notifications arrive, in the conversation itself and in one of its threads.
        deliver()
        model.replyFromNotification(try destination(model, channel: 23), text: "Something else")
        model.replyFromNotification(try destination(model, channel: 23, post: 8, thread: 7), text: "In the thread")
        try await server.wait("delivered") { self.server.calls.filter { $0 == self.create }.count == 3 && !model.sending }
        XCTAssertEqual(model.drafts[23], "First")
        XCTAssertEqual(texts(model), others.union([lost]), "The first message is still unsent")
        await show(23, model)
        await model.send()
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(texts(model), others, "Only the message that arrived is settled")
    }
    func testADeletionNoticeEndsWhenThatMessageIsGone() async throws {
        server.posts = [23: [SessionTestServer.post(7, in: 23), SessionTestServer.post(8, in: 23)]]
        let model = try await start(open: 24)
        model.reportOutcome("Deletion could not be confirmed.", in: 23, about: .deletion(7))
        func deleted(_ id: Int64) {
            model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(23), "post_id": .integer(id), "thread_id": .integer(0)])))
        }
        deleted(8)
        try await server.wait("other message gone") { model.deletedPostIDs.contains(8) }
        XCTAssertEqual(model.sessionNotices.count, 1)
        deleted(7)
        try await server.wait("message gone") { model.deletedPostIDs.contains(7) }
        XCTAssertTrue(model.sessionNotices.isEmpty)
    }
    func testAReactionNoticeEndsWhenThatReactionIsSet() async throws {
        server.posts = [23: [SessionTestServer.post(7, in: 23)]]
        let model = try await start(), first = ChatReactionKind.allCases[0], second = ChatReactionKind.allCases[1]
        server.answers["SYNO.Chat.Post.Reaction.set"] = { [unowned self] fields in
            self.change(7) { $0["reactions"] = ($0["reactions"] as? [[String: Any]] ?? []) + [["sticker_name": self.decoded(fields["sticker_name"]), "user_ids": [10]]] }
            return [:]
        }
        model.liveStatus = .reconnecting
        await model.toggleReaction(try XCTUnwrap(model.posts.first), kind: first)
        XCTAssertEqual(model.sessionNotices.count, 1)
        model.liveStatus = .live
        await model.toggleReaction(try XCTUnwrap(model.posts.first), kind: second)
        XCTAssertNil(model.error); XCTAssertEqual(model.sessionNotices.count, 1, "That was another reaction")
        await model.toggleReaction(try XCTUnwrap(model.posts.first), kind: first)
        XCTAssertNil(model.error); XCTAssertTrue(model.sessionNotices.isEmpty)
    }
    func testADismissedBusyNoticeStaysAway() async throws {
        let usual = NativeChatPreviewModel.busyServerRetryDelay
        NativeChatPreviewModel.busyServerRetryDelay = 50_000_000; defer { NativeChatPreviewModel.busyServerRetryDelay = usual }
        server.greeting = [#"44{"code":603}"#]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("told") { !model.sessionNotices.isEmpty }
        model.dismissNotice(try XCTUnwrap(model.sessionNotices.first).id)
        let tries = server.sockets.count
        try await server.wait("tried again") { self.server.sockets.count > tries + 2 }
        XCTAssertTrue(model.sessionNotices.isEmpty)
        server.greeting = nil
        try await server.wait("live") { model.liveStatus == .live }
    }

    // MARK: Messages that waited behind a failed one

    func testAMessageThatWaitedInAnotherConversationIsReportedToo() async throws {
        let model = try await start()
        server.refusals[create] = 105
        var held = true
        server.holds = { [create] call, _ in held && call == create }
        model.draft = "First"; model.submitMessage()
        try await server.wait("sending") { model.pendingMessages.first?.attempt != nil }
        model.selection = 24
        model.draft = "Second"; model.submitMessage()
        model.selection = 5; held = false
        try await server.wait("failed") { !model.sending }
        XCTAssertEqual(model.drafts[23], "First"); XCTAssertEqual(model.drafts[24], "Second")
        XCTAssertNil(model.error)
        XCTAssertEqual(Set(model.sessionNotices.compactMap(\.leadsToChannelID)), [23, 24])
        XCTAssertTrue(texts(model).contains("Channel 24: Your message was not sent. Your draft is kept."), "\(texts(model))")
    }
    func testAMessageThatWaitedBehindANotificationReplyIsExplained() async throws {
        let model = try await start()
        model.updateWindowVisibility(true, applicationActive: true)
        server.refusals[create] = 105
        var held = true
        server.holds = { [create] call, _ in held && call == create }
        model.replyFromNotification(try destination(model, channel: 24), text: "Reply")
        try await server.wait("sending") { model.pendingMessages.first?.attempt != nil }
        model.draft = "Typed here"; model.submitMessage()
        held = false
        try await server.wait("failed") { !model.sending }
        XCTAssertEqual(model.selection, 23); XCTAssertEqual(model.draft, "Typed here")
        XCTAssertEqual(model.error, "Your message was not sent. Your draft is kept.")
        XCTAssertEqual(model.sessionNotices.compactMap { $0.reply?.channelID }, [24])
    }

    // MARK: Notifications

    func testAHeldNotificationDoesNotStopTheRestOfTheWindow() async throws {
        server.posts = [23: [SessionTestServer.post(7, in: 23)], 24: [SessionTestServer.post(8, in: 24)]]
        let model = try await start()
        model.liveStatus = .reconnecting
        model.receiveNotification(try destination(model, channel: 24, post: 8))
        model.draft = "Written meanwhile"
        model.liveStatus = .live; model.resyncAfterConnection()
        try await server.settle()
        XCTAssertTrue(model.notificationAwaitsReader)
        deliver()
        let position = model.latestHistoryScrollRevision
        await model.send()
        await model.historyTask?.value
        XCTAssertEqual(model.draft, "")
        XCTAssertNotEqual(model.latestHistoryScrollRevision, position, "The sent message comes into view")
        XCTAssertTrue(model.notificationAwaitsReader, "The notification can still be opened")
        model.handleLiveEvent(.init(name: "client.channel.close", payload: .object(["channel_id": .integer(23)])))
        try await server.wait("left") { model.selection != 23 }
        XCTAssertEqual(model.selection, 5, "The window is not left empty")
        model.dismissHeldNotification()
        XCTAssertFalse(model.notificationAwaitsReader); XCTAssertNil(model.notificationRouting.pending)
    }
    func testReadingFailuresAfterAReplyStaySilent() async throws {
        server.posts = [24: [SessionTestServer.post(7, in: 24)]]
        let model = try await start()
        deliver(); server.refusals["SYNO.Chat.Post.Subscribe.view"] = 105
        model.replyFromNotification(try destination(model, channel: 24, post: 8, thread: 7), text: "Reply")
        try await server.wait("tried") { self.server.calls.contains("SYNO.Chat.Post.Subscribe.view") }
        try await server.settle()
        XCTAssertNil(model.error)
        await model.markNotificationRead(try destination(model, channel: 24, post: 8, thread: 7))
        XCTAssertEqual(model.error, "Could not mark everything as read. Try again.", "Asked for by the person")
    }
    func testAReplyThatIsShownAlreadyMarksItsConversationRead() async throws {
        let model = try await start()
        server.posts[23] = [SessionTestServer.post(7, in: 23).merging(["creator_id": 11]) { $1 }]
        server.refusals[create] = 117
        var held = true
        server.holds = { [create] call, _ in held && call == create }
        model.replyFromNotification(try destination(model, channel: 23), text: "Reply")
        try await server.wait("sending") { model.pendingMessages.first?.attempt != nil }
        let arrived = SessionTestServer.post(900, in: 23).merging(["message": "Reply", "create_at": Date().timeIntervalSince1970 * 1000]) { $1 }
        model.posts.append(try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: arrived)))
        let views = server.calls.filter { $0 == "SYNO.Chat.Channel.view" }.count
        held = false
        try await server.wait("read") { self.server.calls.filter { $0 == "SYNO.Chat.Channel.view" }.count > views }
        XCTAssertNil(model.drafts[23]); XCTAssertTrue(model.sessionNotices.isEmpty)
    }
    func testAReplyToAConversationThatIsGoneCanStillBeCopied() async throws {
        let model = try await start()
        model.liveStatus = .reconnecting
        model.replyFromNotification(try destination(model, channel: 99), text: "Too late")
        model.keepUnsentNotificationReplies()
        XCTAssertEqual(model.recoveredThreadEdit?.channelID, 99)
        XCTAssertFalse(model.hasUnsentEncryptedText)
    }

    // MARK: Edits whose answer was lost

    func testGoingBackToTheOriginalTextIsSavedAfterALostEdit() async throws {
        server.posts = [23: [SessionTestServer.post(7, in: 23)]]
        let model = try await start(), owner = UUID()
        try await server.wait("editable") { model.posts.first.map(model.canEditOrDeleteMessage) == true }
        let target = try XCTUnwrap(model.posts.first), original = target.message
        server.refusals["SYNO.Chat.Post.set"] = 105
        model.beginMessageEditing(owner: owner, post: target)
        var saved = await model.edit(target, text: "Changed", owner: owner)
        XCTAssertFalse(saved); XCTAssertFalse(model.editMayHaveBeenSaved(owner: owner), "Refused")
        server.refusals = [:]
        server.answers["SYNO.Chat.Post.set"] = { [unowned self] fields in
            self.change(7) { $0["message"] = self.decoded(fields["message"]); $0["update_at"] = ($0["update_at"] as! Int) + 5000 }
            self.server.unreachable = self.decoded(fields["message"]) == "Changed"
            return [:]
        }
        saved = await model.edit(target, text: "Changed", owner: owner)
        XCTAssertFalse(saved); XCTAssertTrue(model.editMayHaveBeenSaved(owner: owner))
        server.unreachable = false
        saved = await model.edit(target, text: original, owner: owner)
        XCTAssertTrue(saved, model.error ?? "")
        XCTAssertEqual(server.posts[23]?.first?["message"] as? String, original)
        XCTAssertEqual(model.posts.first?.message, original)
    }
    func testASnippetEditThatArrivedCanBeContinued() async throws {
        func file(_ name: String, _ text: String) -> [String: Any] {
            ["name": name, "size": text.utf8.count, "is_image": false, "is_snippet": true, "snippet_lines": 1, "snippet_preview": text, "snippet_preview_more": false]
        }
        SnippetText.text = "one"
        server.posts = [24: [SessionTestServer.post(720, in: 24).merging(["type": "file", "message": "Notes", "file_props": file("notes.txt", "one")]) { $1 }]]
        SessionTestProtocol.server = server
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SnippetText.self]
            return URLSession(configuration: config)
        }
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            try ChatAPIClient(session: session, network: network(), makeAttachmentNetwork: network)
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in SessionTestSocket(greeting: nil) })
        }, notificationDefaults: nil)
        try await connect(model, open: 24)
        try await server.wait("editable") { model.posts.first.map(model.canEditSnippet) == true }
        var loses = true
        server.answers["SYNO.Chat.Post.Snippet.set"] = { [unowned self] fields in
            SnippetText.text = self.decoded(fields["snippet"])
            self.change(720) {
                $0["message"] = self.decoded(fields["message"]); $0["update_at"] = ($0["update_at"] as! Int) + 5000
                $0["file_props"] = file(self.decoded(fields["file_name"]), SnippetText.text)
            }
            self.server.unreachable = loses
            return [:]
        }
        let target = try XCTUnwrap(model.posts.first), review = try await model.snippetSnapshot(target).review
        let sent = NativeSnippetDraft(filename: "notes.txt", caption: "Notes", content: "two")
        let later = NativeSnippetDraft(filename: "notes.txt", caption: "Notes", content: "two and more")
        do { try await model.editSnippet(target, draft: sent, review: review); XCTFail("Reported success") }
        catch { XCTAssertEqual((error as? ChatSnippetEditFailure)?.uncertain, true, "\(error)") }
        server.unreachable = false; loses = false
        let checked = try await model.checkSnippetEdit(target, draft: later, sent: sent, review: review)
        let next = try XCTUnwrap(checked), source = model.loadedPost(target)
        XCTAssertNotEqual(next.revision, review.revision)
        XCTAssertTrue(model.isCurrentSnippetReview(next, post: source), "It can be saved from here")
        try await model.editSnippet(source, draft: later, review: next)
        XCTAssertEqual(SnippetText.text, "two and more")
        // Without knowing what was sent, it is somebody else's change.
        do { _ = try await model.checkSnippetEdit(model.loadedPost(target), draft: sent, sent: sent, review: next); XCTFail("Took over another change") }
        catch { XCTAssertEqual((error as? ChatSnippetEditFailure)?.message.hasPrefix("This snippet was edited elsewhere."), true, "\(error)") }
    }

    // MARK: Saved warnings

    func testAnInterruptedForwardDoesNotClaimThatNothingChanged() async throws {
        server.users.append(["user_id": 11, "username": "other", "nickname": "Other", "type": "human", "human_type": "dsm"])
        server.acls = ["channel_anonymous"]
        server.posts = [23: [SessionTestServer.post(7, in: 23)]]
        let model = try await start()
        var warned: [Bool] = []
        server.answers["SYNO.Chat.Channel.Anonymous.initiate"] = { [unowned self] _ in
            let made = SessionTestServer.channel(40, type: "anonymous")
            self.server.channels.append(made); self.server.members[40] = [10, 11]
            warned.append(model.hasPendingActions)
            model.liveStatus = .reconnecting
            return made
        }
        let snapshot = try await model.loadQuickSwitcher()
        let person = try XCTUnwrap(snapshot.entries.first { $0.channel == nil && $0.person?.user_id == 11 })
        do { _ = try await model.forwardMessage(try XCTUnwrap(model.posts.first), to: [person.id], reviewed: snapshot); XCTFail("Forwarded while offline") }
        catch { XCTAssertTrue(error is CancellationError, "The window then says that a new conversation may exist: \(error)") }
        XCTAssertEqual(warned, [false], "An ordinary start is not a pending action")
        XCTAssertFalse(model.hasPendingActions)
    }
    func testAStartWithoutAnAnswerIsAPendingAction() async throws {
        server.users.append(["user_id": 11, "username": "other", "nickname": "Other", "type": "human", "human_type": "dsm"])
        server.acls = ["channel_anonymous"]
        let model = try await start()
        server.refusals["SYNO.Chat.Channel.Anonymous.initiate"] = 117
        do { try await model.startConversation(with: [11]); XCTFail("Reported success") } catch { }
        XCTAssertEqual(model.pendingConversationStarts.count, 1); XCTAssertTrue(model.hasPendingActions)
    }
    func testAStaleDriveReviewAsksForARefreshAndSendsNothing() async throws {
        server.extraAPIs += ["SYNO.SynologyDrive.Files", "SYNO.SynologyDrive.Settings", "SYNO.SynologyDrive.Sharing", "SYNO.SynologyDrive.TeamFolders"]
        server.members[23] = [10]
        server.answers["SYNO.SynologyDrive.Settings.list"] = { _ in ["sharing_permission": ["public_sharing": true, "internal_link_sharing": true, "invite_sharing": true, "public_force_password": false, "public_force_expiration_days": 0] as [String: Any]] }
        let row: [String: Any] = ["file_id": "123", "name": "Synthetic.txt", "type": "file", "size": 62, "modified_time": 1000, "version_id": "v1", "hash": "synthetic", "encrypted": false, "removed": false, "transient": false,
                                  "capabilities": ["can_read": true, "can_organize": true, "can_share": true], "shared_with": [[String: Any]]()]
        server.answers["SYNO.SynologyDrive.Files.get"] = { _ in row }
        let model = try await start()
        let file = try JSONDecoder().decode(ChatDriveFile.self, from: JSONSerialization.data(withJSONObject: row))
        let review = try await model.reviewDriveFile(file, channelID: 23, rootID: nil, epoch: model.accountGeneration)
        server.members[23] = [10, 11]
        do { _ = try await model.changeDriveAccess(review, draft: .init(scope: .internalLink, role: .viewer)); XCTFail("Used an old review") }
        catch { XCTAssertEqual((error as? ChatDriveAccessFailure)?.stale, true, "\(error)") }
        XCTAssertFalse(server.calls.contains("SYNO.SynologyDrive.Sharing.update"))
    }
    func testAChannelThatIsKnownToBeClosedIsNotAConnectionError() async throws {
        let model = try await start()
        model.handleLiveEvent(.init(name: "client.channel.close", payload: .object(["channel_id": .integer(24)])))
        try await server.wait("closed") { model.knownClosedChannelIDs.contains(24) }
        do { _ = try await model.prepareChannelClose(channelID: 24); XCTFail("Offered to close it again") }
        catch { XCTAssertEqual(error.localizedDescription, "This channel is no longer joined or available for closing.") }
    }
}

/// Answers the one request whose answer is plain text, and passes the others on to the synthetic server.
private final class SnippetText: URLProtocol {
    @MainActor static var text = ""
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
        if request.url?.lastPathComponent == "SYNO.Chat.Post.Snippet", String(decoding: body, as: UTF8.self).contains("method=get") {
            let text = DispatchQueue.main.sync { MainActor.assumeIsolated { Self.text } }
            finish(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!, Data(text.utf8)); return
        }
        var copy = URLRequest(url: request.url!)
        copy.httpMethod = "POST"; copy.httpBody = body
        Self.inner.dataTask(with: copy) { data, response, error in
            if let response, let data { self.finish(response, data) } else { self.client?.urlProtocol(self, didFailWithError: error ?? URLError(.unknown)) }
        }.resume()
    }
    private func finish(_ response: URLResponse, _ data: Data) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
