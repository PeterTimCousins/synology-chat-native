import XCTest
@testable import SynologyChatNative

/// Records that are saved before a request: a refusal or an unsent request releases them, a lost
/// answer keeps them until the person has checked. The same must hold after a restart.
@MainActor final class SwarmLocksTests: XCTestCase {
    private enum Outcome { case refused, unsent, lost }
    private struct Action {
        let name: String, call: String
        let run: @MainActor (NativeChatPreviewModel) async throws -> Void
        let pending: @MainActor (NativeChatPreviewModel) -> Bool
        let clear: @MainActor (NativeChatPreviewModel) throws -> Void
    }
    private let button: [String: Any] = ["post_id": 700, "channel_id": 24, "creator_id": 60, "type": "normal", "message": "Deploy?", "create_at": 700, "update_at": 0,
        "props": ["attachments": [["text": "Ready", "callback_id": "deploy", "actions": [["type": "button", "name": "go", "value": "yes", "text": "Go"]]]]]]

    private func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-locks-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
    private func server() -> SessionTestServer {
        let server = SessionTestServer()
        let bot: (Int, String) -> [String: Any] = { ["user_id": $0, "username": "bot-\($0)", "nickname": $1, "type": "bot", "bot_type": "chatbot", "chatbot_props": ["hide_from_user": false, "purpose": "", "welcome_note": ""] as [String: Any]] }
        server.users += [20, 30].map { ["user_id": $0, "username": "person-\($0)", "nickname": "Person \($0)", "type": "human", "human_type": "dsm"] }
        server.users += [bot(60, "Free bot"), bot(61, "Joined bot")]
        server.channels += [
            SessionTestServer.channel(97, type: "private", more: ["creator_id": 10, "total_member_count": 1]),
            SessionTestServer.channel(80, type: "anonymous", more: ["name": ""]),
            SessionTestServer.channel(71, type: "chatbot", more: ["creator_id": 61, "name": ""])
        ]
        server.members = [97: [10], 80: [10, 30], 71: [10], 5: [10]]
        server.posts = [97: [SessionTestServer.post(200, in: 97)], 24: [button]]
        server.acls = ["channel_close", "channel_archive", "channel_anonymous", "channel_invite", "channel_create", "channel_join", "channel_set"]
        server.extraAPIs = ["SYNO.Chat.Channel.Named", "SYNO.Chat.Channel.Anonymous", "SYNO.Chat.Archive", "SYNO.Chat.Post.Attachment", "SYNO.Chat.Admin.Setting"]
        server.respond = { [unowned server] call, fields in
            switch call {
            case "SYNO.Chat.Channel.list": return fields["is_joined"] == "false" ? ["channels": [[String: Any]]()] : nil
            case "SYNO.Chat.Channel.get": return ["channel": server.channels.first { "\($0["channel_id"]!)" == fields["channel_id"] } ?? [:]]
            case "SYNO.Chat.Archive.list_name": return ["channel_names": ["Channel 97"]]
            case "SYNO.Chat.Archive.list": return ["archives": [[String: Any]]()]
            case "SYNO.Chat.Post.get": return ["posts": server.posts.values.flatMap { $0 }.filter { fields["post_ids"]?.contains("\($0["post_id"]!)") == true || fields["post_id"] == "\($0["post_id"]!)" }]
            default: return nil
            }
        }
        return server
    }
    private func model(_ server: SessionTestServer, _ folder: URL? = nil) async throws -> NativeChatPreviewModel {
        SessionTestProtocol.server = server
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StickerStyle.self, SessionTestProtocol.self]
            return URLSession(configuration: config)
        }
        func place(_ name: String) -> URL? { folder?.appendingPathComponent(name) }
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            try ChatAPIClient(session: session, network: network(), makeAttachmentNetwork: network)
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in
                let socket = SessionTestSocket(greeting: nil)
                server.sockets.append(socket)
                return socket
            })
        }, channelActionJournal: .init(directory: place("channels")), botSubscriptionJournal: .init(directory: place("bots")),
           conversationStartJournal: .init(directory: place("starts")), botActionJournal: .init(directory: place("buttons")),
           promotionJournal: .init(directory: place("conversions")), invitationJournal: .init(directory: place("invitations")),
           webhookActionJournal: .init(directory: place("webhooks")), notificationDefaults: nil)
        await server.connect(model)
        XCTAssertTrue(model.connected, model.error ?? "Not connected")
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 24
        model.loadSelection(); await model.historyTask?.value
        XCTAssertTrue(model.posts.contains { $0.id == 700 }, "\(model.error ?? "No error"), \(model.posts.count), \(server.calls.suffix(8))")
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func arrange(_ outcome: Outcome, _ call: String, on server: SessionTestServer) {
        server.refusals = [:]; server.holds = nil; server.unreachable = false
        switch outcome {
        case .refused: server.refusals[call] = 105
        case .lost: server.refusals[call] = 117
        case .unsent: server.holds = { [unowned server] made, _ in if made == call { server.unreachable = true }; return false }
        }
    }
    private func writes(_ call: String, _ server: SessionTestServer) -> Int { server.calls.filter { $0 == call }.count }

    private var actions: [Action] {
        [
            .init(name: "close", call: "SYNO.Chat.Channel.close",
                  run: { model in _ = try await model.closeChannel(try await model.prepareChannelClose(channelID: 97)) },
                  pending: { $0.pendingChannelClosures[97] != nil }, clear: { try $0.acknowledgeChannelClose(channelID: 97) }),
            .init(name: "archive", call: "SYNO.Chat.Channel.archive",
                  run: { model in _ = try await model.archiveHistory(try await model.prepareHistoryArchive(channelID: 97)) },
                  pending: { $0.pendingHistoryArchives[97] != nil }, clear: { try $0.acknowledgeHistoryArchive(channelID: 97) }),
            .init(name: "start", call: "SYNO.Chat.Channel.Anonymous.initiate",
                  run: { try await $0.startConversation(with: [20]) },
                  pending: { !$0.pendingConversationStarts.isEmpty }, clear: { try $0.acknowledgeConversationStart(try XCTUnwrap($0.pendingConversationStarts.values.first)) }),
            .init(name: "subscribe", call: "SYNO.Chat.Channel.Chatbot.initiate",
                  run: { model in let bots = try await model.loadBots(); _ = try await model.openBot(try XCTUnwrap(bots.entries.first { $0.id == 60 }), catalogue: bots) },
                  pending: { $0.pendingBotSubscriptions[60] != nil }, clear: { try $0.acknowledgeBotSubscription(try XCTUnwrap($0.pendingBotSubscriptions[60])) }),
            .init(name: "unsubscribe", call: "SYNO.Chat.Channel.Chatbot.block",
                  run: { model in let bots = try await model.loadBots(); _ = try await model.unsubscribeBot(try XCTUnwrap(bots.entries.first { $0.id == 61 }), catalogue: bots) },
                  pending: { $0.pendingBotSubscriptions[61] != nil }, clear: { try $0.acknowledgeBotSubscription(try XCTUnwrap($0.pendingBotSubscriptions[61])) }),
            .init(name: "invite", call: "SYNO.Chat.Channel.Named.invite",
                  run: { try await $0.inviteMembers([20], channelID: 97) },
                  pending: { $0.pendingInvitations[97] != nil }, clear: { try $0.acknowledgeInvitationOutcome(try XCTUnwrap($0.pendingInvitations[97]), expectedGeneration: $0.accountGeneration) }),
            .init(name: "convert", call: "SYNO.Chat.Channel.Anonymous.promote",
                  run: { model in
                      model.selection = 80
                      _ = try await model.convertConversation(try await model.loadPromotionSnapshot(channelID: 80), draft: .init(name: "Project-team", mode: .convert, addedMemberIDs: []))
                  },
                  pending: { $0.pendingPromotions[80] != nil }, clear: { try $0.acknowledgePromotionOutcome(try XCTUnwrap($0.pendingPromotions[80]).intent, epoch: $0.accountGeneration) }),
            .init(name: "button", call: "SYNO.Chat.Post.Attachment.trigger",
                  run: { model in
                      let post = try XCTUnwrap(model.posts.first { $0.id == 700 })
                      try await model.triggerBotAction(post, selection: .init(attachmentIndex: 0, actionIndex: 0, attachment: try XCTUnwrap(post.props?.attachments?.first)))
                  },
                  pending: { $0.pendingBotActionReceipts[700] != nil }, clear: { try $0.acknowledgeBotActionOutcome(try XCTUnwrap($0.pendingBotActionReceipts[700])) })
        ]
    }

    func testARefusalOrAnUnsentRequestLocksNothing() async throws {
        for action in actions {
            let server = server(), model = try await model(server, folder())
            for (outcome, expected) in [(Outcome.refused, 1), (.unsent, 1), (.refused, 2)] {
                arrange(outcome, action.call, on: server)
                do { try await action.run(model); XCTFail("\(action.name): reported success") }
                catch { XCTAssertFalse(error is CancellationError, "\(action.name): said nothing"); XCTAssertFalse(error.localizedDescription.contains("confirmed"), "\(action.name): \(error.localizedDescription)") }
                XCTAssertFalse(action.pending(model), "\(action.name) stayed locked after \(outcome)")
                XCTAssertEqual(writes(action.call, server), expected, "\(action.name) could not be tried again after \(outcome)")
            }
            model.signOutLocally()
        }
    }
    func testALostAnswerStaysLockedAcrossARestartUntilThePersonClearsIt() async throws {
        for action in actions {
            let server = server(), folder = folder(), first = try await model(server, folder)
            arrange(.lost, action.call, on: server)
            do { try await action.run(first); XCTFail("\(action.name): reported success") } catch { }
            XCTAssertTrue(action.pending(first), "\(action.name) forgot a lost answer")
            XCTAssertEqual(writes(action.call, server), 1, action.name)
            first.signOutLocally()
            let second = try await model(server, folder)
            XCTAssertTrue(action.pending(second), "\(action.name) was not restored")
            do { try await action.run(second); XCTFail("\(action.name): repeated") } catch { }
            XCTAssertEqual(writes(action.call, server), 1, "\(action.name) was sent twice after a lost answer")
            try action.clear(second)
            XCTAssertFalse(action.pending(second), action.name)
            XCTAssertEqual(writes(action.call, server), 1, "Clearing \(action.name) sends nothing")
            arrange(.refused, action.call, on: server)
            do { try await action.run(second); XCTFail("\(action.name): reported success") } catch { }
            XCTAssertEqual(writes(action.call, server), 2, "\(action.name) could not be tried again after clearing")
            second.signOutLocally()
        }
    }

    func testOnlyAConfirmedArchiveCountsAsArchived() async throws {
        let server = server(), model = try await model(server), action = try XCTUnwrap(actions.first { $0.name == "archive" })
        arrange(.refused, action.call, on: server)
        do { try await action.run(model); XCTFail("Reported success") } catch { }
        XCTAssertNil(model.historyArchiveOutcomes[97], "Adding people must still archive the history first")
        arrange(.lost, action.call, on: server)
        do { try await action.run(model); XCTFail("Reported success") } catch { }
        try action.clear(model)
        XCTAssertEqual(model.historyArchiveOutcomes[97], false)
    }

    // MARK: Requests that never left

    func testOnlyARequestThatNeverLeftCountsAsUnsent() {
        let probe = ChatRequestTrace.Probe()
        for code in [URLError.Code.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .serverCertificateUntrusted] { XCTAssertFalse(probe.mayHaveSent(URLError(code)), "\(code)") }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .badServerResponse] { XCTAssertTrue(probe.mayHaveSent(URLError(code)), "\(code)") }
        XCTAssertTrue(probe.mayHaveSent(CancellationError()))
        let trace = ChatRequestTrace()
        XCTAssertFalse(trace.neverSent, "Nothing is known yet")
        trace.note(sent: false); XCTAssertTrue(trace.neverSent)
        trace.note(sent: true); XCTAssertFalse(trace.neverSent, "One request that left is enough")
        trace.restart(); trace.note(sent: false); XCTAssertTrue(trace.neverSent)
    }

    // MARK: Invitations

    func testARefusalAfterSomePeopleWereAddedStaysUnconfirmedAndNamesTheOthers() async throws {
        let server = server(), model = try await model(server), call = "SYNO.Chat.Channel.Named.invite"
        arrange(.refused, call, on: server)
        server.holds = { [unowned server] made, _ in if made == call { server.members[97] = [10, 20] }; return false }
        do { try await model.inviteMembers([20, 30], channelID: 97); XCTFail("Accepted a refusal") } catch let failure as ChatChannelInvitationFailure { XCTAssertTrue(failure.uncertain) }
        let intent = try XCTUnwrap(model.pendingInvitations[97])
        do { try await model.checkInvitationStatus(intent, expectedGeneration: model.accountGeneration); XCTFail("Everyone was found") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Person 30"), error.localizedDescription); XCTAssertFalse(error.localizedDescription.contains("Person 20")) }
        XCTAssertNotNil(model.pendingInvitations[97]); XCTAssertEqual(writes(call, server), 1)
    }

    // MARK: Buttons of integrations

    func testAnIntegrationThatDidNotAnswerStaysUnknownAndAnUnsentActionSaysSo() async throws {
        let server = server(), model = try await model(server), action = try XCTUnwrap(actions.first { $0.name == "button" })
        // Another conversation is opened while the message is checked, so the row can no longer show why.
        var moved = false
        server.holds = { [unowned model] call, _ in if !moved, call.hasPrefix("SYNO.Chat.Post.") { moved = true; model.selection = 23 }; return false }
        do { try await action.run(model); XCTFail("Reported success") } catch { }
        XCTAssertTrue(moved); XCTAssertEqual(writes(action.call, server), 0); XCTAssertFalse(action.pending(model))
        XCTAssertEqual(model.botActionStatus[700], "The action was not sent. Choose it again.")
        model.selection = 24; await model.historyTask?.value
        arrange(.refused, action.call, on: server); server.refusals[action.call] = 701
        do { try await action.run(model); XCTFail("Reported success") } catch let failure as ChatBotActionFailure { XCTAssertTrue(failure.uncertain) }
        XCTAssertTrue(action.pending(model)); XCTAssertTrue(model.botActionStatus[700]?.contains("did not respond") == true, model.botActionStatus[700] ?? "No status")
        try action.clear(model)
        XCTAssertNil(model.botActionStatus[700]); XCTAssertFalse(action.pending(model))
    }

    // MARK: Chatbots

    func testAChatbotUnblockedElsewhereComesBackWithTheNextChannelRead() async throws {
        let server = server(), model = try await model(server)
        server.answers["SYNO.Chat.Channel.Chatbot.list_blocked"] = { _ in ["blocked_user_ids": [61]] }
        _ = try await model.loadBots()
        XCTAssertTrue(model.blockedBotIDs.contains(61)); XCTAssertFalse(model.channels.contains { $0.id == 71 })
        server.answers["SYNO.Chat.Channel.Chatbot.list_blocked"] = { _ in ["blocked_user_ids": [Int]()] }
        server.sockets.last?.push(#"42["client.channel.update",{"channel_id":24}]"#)
        try await server.wait("the chatbot") { model.blockedBotIDs.isEmpty && model.channels.contains { $0.id == 71 } }
    }

    // MARK: Integrations

    func testARefusedSaveTurnsTheIntegrationOnAgain() async throws {
        let server = server()
        server.acls = ["webhook_read", "webhook_create"]
        server.extraAPIs += ["SYNO.Chat.Webhook.Incoming", "SYNO.Chat.Webhook.Outgoing", "SYNO.Chat.Webhook.Slash", "SYNO.Chat.Chatbot", "SYNO.Chat.Bot", "SYNO.Chat.External"]
        var record: [String: Any] = ["user_id": 100, "creator_id": 10, "nickname": "Reports", "type": "bot", "bot_type": "incoming", "channel_id": 97, "is_disabled": false, "deleted": false, "token": "synthetic-token"]
        let people = server.users, ordinary = server.respond
        server.respond = { call, fields in
            let method = call.split(separator: ".").last ?? ""
            if call == "SYNO.Chat.User.list" { return ["users": people + [record]] }
            if call.hasPrefix("SYNO.Chat.Webhook.Incoming."), method == "get" { return record }
            if call.hasPrefix("SYNO.Chat.Bot."), method == "disable" || method == "enable" { record["is_disabled"] = method == "disable"; return [:] }
            return ordinary?(call, fields)
        }
        let model = try await model(server), original = try await model.loadWebhook(100, kind: .incoming)
        var draft = ChatWebhookDraft(original.detail); draft.nickname = "Renamed reports"
        server.refusals = ["SYNO.Chat.Bot.set": 704, "SYNO.Chat.Webhook.Incoming.set": 704]
        do { _ = try await model.saveWebhook(draft, original: original); XCTFail("Accepted a refusal") }
        catch let failure as ChatWebhookFailure {
            XCTAssertFalse(failure.uncertain, failure.message); XCTAssertEqual(failure.current?.detail.nickname, "Reports"); XCTAssertEqual(failure.current?.detail.is_disabled, false)
        }
        XCTAssertEqual(record["is_disabled"] as? Bool, false, "A refused change must not leave the integration switched off")
        XCTAssertTrue(model.pendingWebhookActions.isEmpty); XCTAssertFalse(model.uncertainWebhookIDs.contains(100))
    }

    // MARK: Stickers

    func testAStickerThatFailedElsewhereIsReportedUntilItIsDismissed() async throws {
        let server = server(), call = "SYNO.Chat.Post.create"
        server.extraAPIs += ["SYNO.Chat.Sticker"]
        server.answers["SYNO.Chat.Sticker.list"] = { _ in ["categories": [["category_id": 1, "name": "Dogs", "stickers": [["sticker_id": 1, "name": "dog_01"] as [String: Any]]] as [String: Any]]] }
        let model = try await model(server), name = "dog_01"
        await model.stickers.load()
        XCTAssertTrue(model.stickers.contains(name), model.stickers.error ?? "No stickers")
        arrange(.lost, call, on: server)
        await model.sendSticker(name, to: try XCTUnwrap(model.stickerDestination(inThread: false)))
        XCTAssertNil(model.error)
        let notice = try XCTUnwrap(model.sessionNotices.first { $0.kind == .delivery })
        XCTAssertEqual(notice.leadsToChannelID, 24); XCTAssertTrue(notice.text.contains("could not be confirmed"))
        model.dismissNotice(notice.id)
        arrange(.refused, call, on: server)
        await model.sendSticker(name, to: try XCTUnwrap(model.stickerDestination(inThread: false)))
        XCTAssertNotNil(model.error); XCTAssertFalse(model.sessionNotices.contains { $0.kind == .delivery })
        let place = try XCTUnwrap(model.stickerDestination(inThread: false))
        model.liveStatus = .connecting
        await model.sendSticker(name, to: place)
        XCTAssertEqual(model.error, "The sticker was not sent. Wait until Chat is connected again.")
    }

    // MARK: Polls

    func testAPollThatCannotBeSentNowIsNotReportedAsUnconfirmed() async throws {
        let server = server(), model = try await model(server)
        model.sending = true; defer { model.sending = false }
        do { _ = try await model.createPoll(.init()); XCTFail("Created a poll") }
        catch let failure as ChatPollCreationFailure {
            XCTAssertTrue(failure.knownUnsent); XCTAssertTrue(failure.localizedDescription.contains("then create the poll again"), failure.localizedDescription)
        }
        XCTAssertTrue(model.pendingPollCreations.isEmpty)
    }

    // MARK: Encryption

    func testARefusedKeyChangeCanBeTriedAgainAndAnUnknownOneCanBeCleared() async throws {
        let coordinator = ChatEncryptionChangeCoordinator(journal: .init(directory: folder()))
        coordinator.activate(scope: String(repeating: "a", count: 64), ownerID: 10)
        let before = ChatEncryptionManagementSnapshot(owner: .init(userID: 10, pair: .init(public_key: "", private_key_enc: "")), accountGeneration: 4, connectionID: "synthetic")
        let setup = ChatEncryptionChange.setup(password: "Synthetic new password", confirmation: "Synthetic new password")
        var writes = 0
        func attempt(_ code: Int) async -> Error? {
            do { _ = try await coordinator.perform(setup, original: before, read: { before }, dispatch: { _, _ in writes += 1; throw ChatAPIError.server(code) }, check: {}); return nil } catch { return error }
        }
        for _ in 0..<2 {
            let refusal = await attempt(105)
            XCTAssertEqual((refusal as? ChatAPIError)?.isDefiniteRefusal, true); XCTAssertNil(coordinator.pending)
        }
        XCTAssertEqual(writes, 2)
        for code in [117, -1] {
            let unknown = await attempt(code); XCTAssertNotNil(unknown)
            let record = try XCTUnwrap(coordinator.pending, "Code \(code) is not a clear refusal")
            let sent = writes, repeated = await attempt(105)
            XCTAssertNotNil(repeated); XCTAssertEqual(writes, sent, "Sent twice after a lost answer")
            try coordinator.acknowledge(record); XCTAssertNil(coordinator.pending)
        }
    }
    #if DEBUG
    private func encrypted(_ directory: URL) async throws -> (NativeChatPreviewModel, InvitationIntegrationBackend) {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let state = try InvitationIntegrationBackend(fixture: JSONDecoder().decode(InvitationIntegrationFixture.self, from: Data(contentsOf: file)), encrypted: true)
        state.allowAnonymous = true; InvitationIntegrationProtocol.backend = state
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [InvitationIntegrationProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        }, encryptedCreationJournal: .init(directory: directory.appendingPathComponent("creations")), encryptedConversationJournal: .init(directory: directory.appendingPathComponent("starts")))
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://invitation-integration.invalid")!, sid: "synthetic", synoToken: "synthetic"), username: "synthetic-inviter", importedFromOfficialApp: false))
        XCTAssertTrue(model.connected, model.error ?? "Not connected"); model.suspendLiveForProbe(); model.selection = 23
        try model.unlockEncryption(password: state.fixture.password); await model.historyTask?.value
        model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return (model, state)
    }
    func testARefusedEncryptedConversationOrChannelCanBeTriedAgain() async throws {
        let (model, state) = try await encrypted(folder())
        state.refusals = ["initiate": 105, "create": 105]
        do { try await model.startEncryptedConversation(with: [20], reviewed: try await model.loadQuickSwitcher()); XCTFail("Accepted a refusal") } catch { }
        XCTAssertTrue(model.pendingEncryptedConversationStarts.isEmpty)
        do { _ = try await model.createChannel(name: "Synthetic-encrypted", purpose: "", kind: .private, encrypted: true); XCTFail("Accepted a refusal") } catch { }
        XCTAssertTrue(model.pendingEncryptedCreations.isEmpty)
        state.refusals = ["create": 117]
        do { _ = try await model.createChannel(name: "Synthetic-encrypted", purpose: "", kind: .private, encrypted: true); XCTFail("Accepted a failure") } catch { }
        XCTAssertEqual(model.pendingEncryptedCreations.count, 1, "117 can also follow a change that was made")
        try model.acknowledgeEncryptedCreation(try XCTUnwrap(model.pendingEncryptedCreations.values.first), expectedGeneration: model.accountGeneration)
        state.refusals = [:]
        let made = try await model.createChannel(name: "Synthetic-encrypted", purpose: "", kind: .private, encrypted: true)
        XCTAssertEqual(made.id, 96); XCTAssertEqual(state.creates.count, 1)
    }
    func testARefusedJoinAfterCreationStaysPendingBecauseTheChannelExists() async throws {
        let (model, state) = try await encrypted(folder())
        state.refusals = ["join": 105]
        do { _ = try await model.createChannel(name: "Synthetic-encrypted", purpose: "", kind: .private, encrypted: true); XCTFail("Accepted a refusal") } catch { }
        XCTAssertEqual(model.pendingEncryptedCreations.values.first?.channelID, 96)
        do { _ = try await model.createChannel(name: "Synthetic-encrypted", purpose: "", kind: .private, encrypted: true); XCTFail("Created a second channel") } catch { }
        XCTAssertEqual(state.creates.count, 1)
    }
    #endif

    // MARK: Drive

    func testARefusedDriveChangeIsNotUnknownAndTheFileCanBeReadAgain() async throws {
        let server = server()
        server.extraAPIs += ["SYNO.SynologyDrive.Files", "SYNO.SynologyDrive.Settings", "SYNO.SynologyDrive.Sharing", "SYNO.SynologyDrive.TeamFolders"]
        var shared: [[String: Any]] = []
        let ordinary = server.respond
        server.respond = { call, fields in
            switch call {
            case "SYNO.Chat.Admin.Setting.get": return ["allow_drive_upload": true]
            case "SYNO.SynologyDrive.Settings.list": return ["sharing_permission": ["public_sharing": true, "internal_link_sharing": true, "invite_sharing": true, "public_force_password": false, "public_force_expiration_days": 0] as [String: Any]]
            case "SYNO.SynologyDrive.Files.get":
                return ["file_id": "123", "name": "Synthetic.txt", "type": "file", "size": 62, "modified_time": 1000, "version_id": "v1", "hash": "synthetic", "encrypted": false, "removed": false, "transient": false,
                        "capabilities": ["can_read": true, "can_organize": true, "can_share": true], "shared_with": shared]
            default: return ordinary?(call, fields)
            }
        }
        let model = try await model(server)
        let file = try JSONDecoder().decode(ChatDriveFile.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(server.respond?("SYNO.SynologyDrive.Files.get", [:]))))
        let review = try await model.reviewDriveFile(file, channelID: 24, rootID: nil, epoch: model.accountGeneration)
        let draft = ChatDriveAccessDraft(scope: .internalLink, role: .viewer)
        for (code, uncertain) in [(105, false), (117, true)] {
            server.refusals["SYNO.SynologyDrive.Sharing.update"] = code
            do { _ = try await model.changeDriveAccess(review, draft: draft); XCTFail("Accepted \(code)") }
            catch let failure as ChatDriveAccessFailure { XCTAssertEqual(failure.uncertain, uncertain, "\(code): \(failure.message)") }
        }
        shared = [["type": "internal", "role": "viewer", "inherited": false]]
        let fresh = try await model.refreshDriveReview(review)
        XCTAssertEqual(fresh.file.id, review.file.id); XCTAssertEqual(fresh.file.shared_with.count, 1)
    }
}

private final class StickerStyle: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.lastPathComponent == "style.css" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/css"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(".sticker-dog_01 { width:128px; height:128px; background-image:url(images/sticker/1x/dogs.png); background-position:0px 0px; }".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
