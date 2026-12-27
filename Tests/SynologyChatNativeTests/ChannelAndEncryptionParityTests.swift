#if DEBUG
import XCTest
import SwiftUI
@testable import SynologyChatNative

@MainActor final class ChannelAndEncryptionParityTests: XCTestCase {
    private func makeModel(_ server: ParityServer, selection: Int64 = 23, unlock: Bool = true) async throws -> NativeChatPreviewModel {
        ParityProtocol.server = server
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ParityProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        })
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://parity.invalid")!, sid: "synthetic", synoToken: "synthetic"), username: "synthetic-self", importedFromOfficialApp: false))
        XCTAssertTrue(model.connected, model.error ?? "Not connected")
        model.suspendLiveForProbe(); model.selection = selection
        if unlock { try model.unlockEncryption(password: server.fixture.password) }
        model.loadSelection(); await model.historyTask?.value
        model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally(); ParityProtocol.server = nil }
        return model
    }
    private func user(_ id: Int64, _ model: NativeChatPreviewModel) throws -> ChatUser { try XCTUnwrap(model.directory.first { $0.user_id == id }) }
    private func channel(_ id: Int64, _ model: NativeChatPreviewModel) throws -> ChatChannel { try XCTUnwrap(model.channels.first { $0.id == id }) }
    private func opensWithPeerKey(_ envelope: String?, _ id: Int64, _ server: ParityServer) throws -> Bool {
        let pair = try XCTUnwrap(server.pairs[id])
        let key = try ChatContentCrypto.unwrapChannelKey(XCTUnwrap(envelope), publicKey: ChatContentCrypto.decodeBase64(pair.public_key), privateKey: ChatContentCrypto.unlockPrivateKey(pair.private_key_enc, password: server.peerPassword))
        return try key == ChatContentCrypto.decodeBase64(server.fixture.channelKey)
    }

    // MARK: Encryption policy

    func testDisabledEncryptionHidesOnlyNewEncryption() async throws {
        let server = try ParityServer(); server.allowEncryption = false
        let model = try await makeModel(server)
        XCTAssertTrue(model.serverPolicy.encryptionDisabled)
        XCTAssertFalse(model.canCreateEncryptedChannel); XCTAssertFalse(model.offersEncryptionSetup)
        XCTAssertFalse(model.canRemindAboutEncryption(try user(40, model)))
        XCTAssertTrue(model.encryptionUnlocked); XCTAssertTrue(model.canRead(23), "Existing encrypted conversations stay readable")
        XCTAssertTrue(model.showsEncryptionSettings, "An account with keys can still manage them")
        do { try await model.createChannel(name: "New-private", purpose: "", kind: .private, encrypted: true); XCTFail("Created an encrypted channel") } catch { }
        XCTAssertTrue(server.writes.isEmpty)
        let review = try await model.loadQuickSwitcher()
        do { try await model.startEncryptedConversation(with: [30], reviewed: review); XCTFail("Started an encrypted conversation") } catch { }
        try await model.startEncryptedConversation(with: [20], reviewed: review)
        XCTAssertEqual(model.selection, 24, "The existing encrypted conversation still opens"); XCTAssertTrue(server.writes.isEmpty)
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_encryption": .bool(true)])))
        XCTAssertTrue(model.canCreateEncryptedChannel)
    }
    func testEncryptionSetupNeedsAKnownRefusalToDisappear() async throws {
        let server = try ParityServer(); server.allowEncryption = nil
        let allowed = try await makeModel(server)
        XCTAssertTrue(allowed.offersEncryptionSetup); XCTAssertFalse(allowed.serverPolicy.encryptionDisabled)
        server.acl["channel_encryption"] = false
        let refused = try await makeModel(server)
        XCTAssertFalse(refused.offersEncryptionSetup); XCTAssertTrue(refused.canCreateEncryptedChannel, "The permission covers account setup only")
    }

    // MARK: Pins and files in encrypted conversations

    func testUnlockedEncryptedConversationListsPinsAndFilesWithoutSendingText() async throws {
        let server = try ParityServer(), model = try await makeModel(server)
        XCTAssertTrue(model.canBrowsePinsAndFiles(23)); XCTAssertFalse(model.canBrowseHashtags(23)); XCTAssertFalse(model.canBrowseConversationContent(23))
        server.searches = []
        let pins = try await model.pinnedMessages(channelID: 23, query: "secret", offset: 0)
        XCTAssertEqual(pins.search_results.map(\.id), [1]); XCTAssertEqual(server.searches.last?["keyword"], "\"\""); XCTAssertEqual(server.searches.last?["has"], #"["pin"]"#)
        XCTAssertTrue(model.canPin(try XCTUnwrap(pins.search_results.first)))
        let files = try await model.conversationFiles(channelID: 23, query: "secret", offset: 0, options: .init(sort: .name, category: .images))
        XCTAssertEqual(files.search_results.map(\.id), [2])
        XCTAssertEqual(server.searches.last?["keyword"], "\"\""); XCTAssertEqual(server.searches.last?["sort_by"], "\"create_at\""); XCTAssertEqual(server.searches.last?["file_type"], "[]")
        XCTAssertFalse(server.searches.contains { $0.values.contains { $0.contains("secret") } })
        XCTAssertEqual(model.attachmentName(try XCTUnwrap(files.search_results.first)), "Synthetic plan.pdf")
        let image = try await renderEvidence(NativeConversationLibrary(model: model, channelID: 23) { }, name: "encrypted-files", width: 420, height: 560)
        XCTAssertGreaterThan(image.pixelsWide, 0)
        model.lockEncryption(reload: false)
        XCTAssertFalse(model.canBrowsePinsAndFiles(23))
        do { _ = try await model.pinnedMessages(channelID: 23, query: "", offset: 0); XCTFail("Locked pins were read") } catch { }
    }
    func testPinningInAnUnlockedEncryptedConversationIsConfirmed() async throws {
        let server = try ParityServer(), model = try await makeModel(server)
        let post = try XCTUnwrap(model.posts.first { $0.id == 1 })
        let unpinned = await model.setPinned(post, enabled: false)
        XCTAssertTrue(unpinned, model.error ?? ""); XCTAssertEqual(server.writes.map(\.method), ["unpin"])
    }

    // MARK: Restoring access

    func testRestoringAccessSendsOneRequestSealedForTheFreshKey() async throws {
        let server = try ParityServer(); server.broken[23] = [20]
        let model = try await makeModel(server)
        await model.refreshMemberAccess(channelID: 23)
        XCTAssertEqual(model.membersWithoutAccess(23), [20]); XCTAssertTrue(server.writes.isEmpty, "Checking access sends nothing")
        let person = try user(20, model)
        XCTAssertTrue(model.canRestoreAccess(for: person, channel: try channel(23, model)))
        XCTAssertFalse(model.canRestoreAccess(for: try user(30, model), channel: try channel(23, model)), "Only members without access")
        // The person resets their encryption again after this window opened.
        server.pairs[20] = try ChatEncryptionManagement.generateKeyPair(password: server.peerPassword, confirmation: server.peerPassword)
        try await model.restoreAccess(for: person, channelID: 23)
        XCTAssertEqual(server.writes.count, 1)
        let write = try XCTUnwrap(server.writes.first)
        XCTAssertEqual(write.api, "SYNO.Chat.Channel"); XCTAssertEqual(write.method, "rescue"); XCTAssertEqual(write.fields["version"], "2")
        XCTAssertEqual(write.fields["user_id"], "20"); XCTAssertEqual(write.fields["channel_id"], "23")
        XCTAssertTrue(try opensWithPeerKey(write.string("channel_key_enc"), 20, server))
        XCTAssertTrue(model.membersWithoutAccess(23).isEmpty); XCTAssertFalse(model.channelManagementBusy)
        do { try await model.restoreAccess(for: person, channelID: 23); XCTFail("Restored twice") } catch { }
        XCTAssertEqual(server.writes.count, 1)
    }
    func testLostRestoreReplyIsSettledByReadingAndNeverRepeated() async throws {
        let server = try ParityServer(); server.broken[23] = [20]; server.dropReplyTo = "rescue"
        let model = try await makeModel(server), person = try user(20, model)
        await model.refreshMemberAccess(channelID: 23)
        do { try await model.restoreAccess(for: person, channelID: 23); XCTFail("Accepted a lost reply") } catch { }
        XCTAssertTrue(model.accessRecoveryUnconfirmed(20, channelID: 23)); XCTAssertFalse(model.canRestoreAccess(for: person, channel: try channel(23, model)))
        do { try await model.restoreAccess(for: person, channelID: 23); XCTFail("Repeated an unconfirmed request") } catch { }
        XCTAssertEqual(server.writes.count, 1)
        await model.refreshMemberAccess(channelID: 23)
        XCTAssertFalse(model.accessRecoveryUnconfirmed(20, channelID: 23)); XCTAssertTrue(model.membersWithoutAccess(23).isEmpty)
    }
    func testRefusedOrUnnecessaryRestoreLeavesNothingPending() async throws {
        let server = try ParityServer(); server.broken[23] = [20]; server.refuse = ["rescue": 400]
        let model = try await makeModel(server), person = try user(20, model)
        await model.refreshMemberAccess(channelID: 23)
        do { try await model.restoreAccess(for: person, channelID: 23); XCTFail("Accepted a refusal") } catch { }
        XCTAssertFalse(model.accessRecoveryUnconfirmed(20, channelID: 23)); XCTAssertEqual(server.writes.count, 1)
        // Someone else restored access meanwhile.
        server.refuse = [:]; server.broken[23] = []
        do { try await model.restoreAccess(for: person, channelID: 23); XCTFail("Sent a needless request") } catch { }
        XCTAssertEqual(server.writes.count, 1); XCTAssertTrue(model.membersWithoutAccess(23).isEmpty)
        model.lockEncryption(reload: false)
        XCTAssertFalse(model.canRestoreAccess(for: person, channel: try channel(23, model)))
    }
    func testLiveEventsTrackBrokenMembersAndAccountChangesForgetThem() async throws {
        let model = try await makeModel(ParityServer())
        model.handleLiveEvent(.init(name: "client.channel.brokenuser", payload: .object(["channel_id": .integer(23), "user_id": .integer(30)])))
        XCTAssertEqual(model.membersWithoutAccess(23), [30])
        model.handleLiveEvent(.init(name: "client.broadcast", payload: .object(["type": .string("channel.rescue"), "data": .object(["channel_id": .integer(23), "user_id": .integer(30)])])))
        XCTAssertTrue(model.membersWithoutAccess(23).isEmpty)
        model.handleLiveEvent(.init(name: "client.channel.brokenuser", payload: .object(["channel_id": .integer(23), "user_id": .integer(30)])))
        let access = model.memberAccess, account = model.accountGeneration
        model.signOutLocally()
        XCTAssertTrue(access.withoutAccess(channelID: 23, account: account + 1).isEmpty)
    }
    func testRestoredOwnAccessReloadsTheOpenConversationWithoutSigningInAgain() async throws {
        let server = try ParityServer(), good = server.fixture.wrappedChannelKey
        func setEnvelope(_ value: String) { server.channels = server.channels.map { $0["channel_id"] as? Int64 == 23 ? $0.merging(["channel_key_enc": value]) { _, new in new } : $0 } }
        setEnvelope(try ChatContentCrypto.wrapChannelKey(Data(repeating: 7, count: 32), publicKey: ChatContentCrypto.decodeBase64(XCTUnwrap(server.pairs[20]).public_key)))
        let model = try await makeModel(server)
        XCTAssertTrue(model.hasUnusableKey(try channel(23, model))); XCTAssertFalse(model.canRead(23))
        setEnvelope(good)
        model.handleLiveEvent(.init(name: "client.broadcast", payload: .object(["type": .string("channel.rescue"), "data": .object(["channel_id": .integer(23), "user_id": .integer(10), "channel_key_enc": .string(good)])])))
        for _ in 0..<100 where !(model.canRead(23) && !model.posts.isEmpty) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(model.canRead(23)); XCTAssertFalse(model.posts.isEmpty); XCTAssertTrue(server.writes.isEmpty)
    }
    func testMemberListOffersRestoreOnlyForBrokenMembers() async throws {
        let server = try ParityServer(); server.broken[23] = [20]
        let model = try await makeModel(server)
        await model.refreshMemberAccess(channelID: 23)
        _ = try await renderEvidence(NativeConversationMembersView(model: model, channel: channel(23, model)), name: "restore-access", width: 460, height: 460)
        XCTAssertTrue(server.writes.isEmpty)
    }

    // MARK: Creating a channel with people

    func testCreatingAChannelThenAddingPeopleAreSeparateSteps() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        let people = try [user(20, model), user(30, model)]
        let made = try await model.createChannel(name: "New-private", purpose: "", kind: .private)
        XCTAssertEqual(server.writes.map(\.method), ["create", "join"]); XCTAssertEqual(model.selection, made.id)
        try await model.addPeople(people, to: made)
        XCTAssertEqual(server.writes.map(\.method), ["create", "join", "invite"]); XCTAssertEqual(server.members[made.id], [10, 20, 30])
        try await model.addPeople(people, to: made)
        XCTAssertEqual(server.writes.count, 3, "People already in the channel are not invited again")
    }
    func testAFailedInvitationNeverRepeatsCreation() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        let made = try await model.createChannel(name: "New-private", purpose: "", kind: .private, opening: false)
        XCTAssertEqual(model.selection, 25, "A channel made from another form does not take over the window")
        server.refuse = ["invite": 105]
        do { try await model.addPeople([try user(20, model)], to: made); XCTFail("Accepted a refused invitation") } catch { XCTAssertFalse(model.addingFailure(error).isEmpty) }
        XCTAssertNil(model.pendingInvitations[made.id], "A clear refusal is not an unconfirmed invitation")
        do { try await model.addPeople([try user(20, model)], to: made); XCTFail("Accepted a refused invitation") } catch { }
        XCTAssertEqual(server.writes.map(\.method), ["create", "join", "invite", "invite"])
        _ = try await renderEvidence(NativeCreateChannelView.renderFixture(model: model, encrypted: false, created: made, addFailure: "Membership could not be confirmed."), name: "channel-created-partial", width: 520, height: 260)
    }
    func testEncryptedChannelKeepsOnlyPeopleWithKeysAndSealsTheKeyForThem() async throws {
        let server = try ParityServer(), model = try await makeModel(server)
        XCTAssertTrue(model.canAddDuringCreation(encrypted: false, to: try user(40, model))); XCTAssertFalse(model.canAddDuringCreation(encrypted: true, to: try user(40, model)))
        XCTAssertFalse(model.canAddDuringCreation(encrypted: false, to: try user(10, model))); XCTAssertFalse(model.canAddDuringCreation(encrypted: false, to: try user(50, model)))
        let made = try await model.createChannel(name: "Secret-plan", purpose: "", kind: .private, encrypted: true)
        do { try await model.addPeople([try user(40, model)], to: made); XCTFail("Invited someone without keys") } catch { }
        XCTAssertFalse(server.writes.contains { $0.method == "invite" })
        try await model.addPeople([try user(20, model)], to: made)
        XCTAssertEqual(server.members[made.id], [10, 20]); XCTAssertEqual(server.writes.last?.fields["user_ids"], "[20]")
    }
    func testNewChannelFormRendersThePeoplePicker() async throws {
        let model = try await makeModel(ParityServer())
        _ = try await renderEvidence(NativeCreateChannelView.renderFixture(model: model, encrypted: true, members: [20]), name: "new-channel-people", width: 520, height: 720)
    }

    // MARK: Conversation size

    func testNinePeopleIsTheLimitForAConversation() async throws {
        XCTAssertNoThrow(try ChatConversationLimit.validate(peers: 8)); XCTAssertThrowsError(try ChatConversationLimit.validate(peers: 9))
        let server = try ParityServer(), model = try await makeModel(server), review = try await model.loadQuickSwitcher()
        do { try await model.startConversation(with: Set(60...68), reviewed: review); XCTFail("Started an oversized conversation") } catch { XCTAssertEqual(error.localizedDescription, "Conversations are limited to 9 people, including you.") }
        do { try await model.startEncryptedConversation(with: Set(60...68), reviewed: review); XCTFail("Started an oversized encrypted conversation") } catch { }
        XCTAssertTrue(server.writes.isEmpty)
    }

    // MARK: Hiding earlier messages

    func testHidingHistoryArchivesBeforeInviting() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25), team = try channel(25, model)
        XCTAssertTrue(model.offersHistoryHiding(team)); XCTAssertTrue(model.offersHistoryHiding(try channel(23, model)))
        let review = try await model.invitationSnapshot(channelID: 25)
        try await model.archiveThenInvite([30], channelID: 25, reviewed: review)
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"]); XCTAssertEqual(server.members[25], [10, 20, 30])
    }
    func testEncryptedHistoryIsArchivedBeforeTheSealedInvitation() async throws {
        let server = try ParityServer(), model = try await makeModel(server); server.latestPost[23] = 2; server.members[23] = [10, 20]
        let review = try await model.invitationSnapshot(channelID: 23)
        try await model.archiveThenInvite([30], channelID: 23, reviewed: review)
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"]); XCTAssertEqual(server.members[23], [10, 20, 30])
        let envelopes = try JSONDecoder().decode([String].self, from: Data(XCTUnwrap(server.writes.last?.fields["channel_key_encs"]).utf8))
        XCTAssertTrue(try opensWithPeerKey(envelopes.first, 30, server))
    }
    func testAnEncryptedArchiveWithoutAConfirmedResultAddsNobody() async throws {
        for refused in [true, false] {
            let server = try ParityServer(), model = try await makeModel(server); server.latestPost[23] = 2; server.members[23] = [10, 20]
            if refused { server.refuse = ["archive": 105] } else { server.hidesArchive = true }
            let review = try await model.invitationSnapshot(channelID: 23)
            do { try await model.archiveThenInvite([30], channelID: 23, reviewed: review); XCTFail("Invited without a confirmed archive") } catch { }
            do { try await model.archiveThenInvite([30], channelID: 23, reviewed: review); XCTFail("Repeated the archive") } catch { }
            // A clear refusal changed nothing and may be tried again. An unknown result may not.
            XCTAssertEqual(server.writes.map(\.method), refused ? ["archive", "archive"] : ["archive"]); XCTAssertEqual(server.members[23], [10, 20])
        }
    }
    func testAFailedEncryptedInvitationIsReportedAfterTheArchiveAndNotRepeated() async throws {
        let server = try ParityServer(), model = try await makeModel(server); server.latestPost[23] = 2; server.members[23] = [10, 20]; server.refuse = ["invite": 105]
        let review = try await model.invitationSnapshot(channelID: 23)
        do { try await model.archiveThenInvite([30], channelID: 23, reviewed: review); XCTFail("Accepted a refused invitation") } catch { XCTAssertTrue(error is ChatHistoryArchivedError) }
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"])
    }
    func testSomeoneWithoutKeysNeverCausesAnEncryptedArchive() async throws {
        let server = try ParityServer(), model = try await makeModel(server); server.latestPost[23] = 2; server.members[23] = [10, 20]
        let review = try await model.invitationSnapshot(channelID: 23)
        do { try await model.archiveThenInvite([40], channelID: 23, reviewed: review); XCTFail("Archived for an invitation that cannot be sealed") } catch { }
        XCTAssertTrue(server.writes.isEmpty)
    }
    func testAChangedKeyIsNoticedBeforeAnythingIsArchived() async throws {
        for ownKeysReopened in [false, true] {
            let server = try ParityServer(), model = try await makeModel(server); server.latestPost[23] = 2; server.members[23] = [10, 20]
            let review = try await model.invitationSnapshot(channelID: 23)
            if ownKeysReopened { model.lockEncryption(reload: false); try model.unlockEncryption(password: server.fixture.password) }
            else { server.pairs[30] = try ChatEncryptionManagement.generateKeyPair(password: server.peerPassword, confirmation: server.peerPassword) }
            do { try await model.archiveThenInvite([30], channelID: 23, reviewed: review); XCTFail("Used an outdated review") }
            catch { XCTAssertEqual(error.localizedDescription, "An invitation recipient or encryption key changed. Refresh and review the people before inviting them.") }
            XCTAssertTrue(server.writes.isEmpty, "Archiving cannot be undone")
            try await model.archiveThenInvite([30], channelID: 23, reviewed: model.invitationSnapshot(channelID: 23))
            XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"], "A new review can go ahead")
        }
    }
    func testAFailedInvitationNeverSaysThatArchivedMessagesCanBeRead() async throws {
        let server = try ParityServer(), model = try await makeModel(server); server.latestPost[23] = 2; server.members[23] = [10, 20]; server.refuse = ["invite": 105]
        let review = try await model.invitationSnapshot(channelID: 23)
        let screen = ParityScreen(NativeAddMembersView.renderFixture(model: model, snapshot: review, selected: [30], error: nil), width: 540, height: 600)
        defer { screen.close() }
        try await screen.settle()
        try await screen.press("Hide earlier messages from new members")
        try await screen.press("Add people"); try await screen.sheet()
        try await screen.press("Archive and add")
        try await screen.wait("The failure was not shown") { screen.texts.contains { $0.hasPrefix("Earlier messages were archived, but the invitation did not finish.") } }
        XCTAssertFalse(screen.shows("New members can read earlier messages in this encrypted channel."))
        XCTAssertFalse(screen.shows("Earlier messages are now archived. You can add people."), "The invitation has to be checked first")
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"])
    }
    func testEncryptedMembersFormOffersHidingAndKeepsTheReminderWhileItIsOff() async throws {
        let server = try ParityServer(), model = try await makeModel(server); server.members[23] = [10, 20]
        let review = try await model.invitationSnapshot(channelID: 23)
        let screen = ParityScreen(NativeAddMembersView.renderFixture(model: model, snapshot: review, selected: [30], error: nil), width: 540, height: 600)
        defer { screen.close() }
        try await screen.settle()
        XCTAssertTrue(screen.shows("New members can read earlier messages in this encrypted channel."))
        try await screen.press("Hide earlier messages from new members"); try await screen.settle()
        XCTAssertFalse(screen.shows("New members can read earlier messages in this encrypted channel."))
        _ = try await renderEvidence(NativeAddMembersView.renderFixture(model: model, snapshot: review, selected: [30], error: nil), name: "encrypted-hide-history", width: 540, height: 600)
    }
    func testAnArchivedEncryptedHistoryIsNotCalledReadableAfterTheInvitationFails() async throws {
        let server = try ParityServer(), model = try await makeModel(server); server.latestPost[23] = 2; server.members[23] = [10, 20]; server.refuse = ["invite": 105]
        let review = try await model.invitationSnapshot(channelID: 23), readable = "New members can read earlier messages in this encrypted channel."
        let screen = ParityScreen(NativeAddMembersView.renderFixture(model: model, snapshot: review, selected: [30], error: nil), width: 540, height: 600)
        defer { screen.close() }
        try await screen.settle(); XCTAssertTrue(screen.shows(readable))
        try await screen.press("Hide earlier messages from new members")
        try await screen.press("Add people"); try await screen.sheet(); try await screen.press("Archive and add")
        try await screen.wait("The failure was not explained") { screen.texts.contains { $0.hasPrefix("Earlier messages were archived, but the invitation did not finish.") } }
        try await screen.settle()
        XCTAssertFalse(screen.shows(readable)); XCTAssertFalse(screen.shows("Earlier messages are now archived. You can add people."), "The invitation still needs review")
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"])
    }

    // MARK: Turning encryption on inside a form

    func testReadinessNamesTheStepEncryptionNeedsFirst() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25, unlock: false)
        XCTAssertEqual(model.encryptionReadiness(creatingChannel: true), .unlock); XCTAssertEqual(model.encryptionReadiness(creatingChannel: false), .unlock)
        try model.unlockEncryption(password: server.fixture.password)
        XCTAssertEqual(model.encryptionReadiness(creatingChannel: true), .ready)
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_encryption": .bool(false)])))
        XCTAssertEqual(model.encryptionReadiness(creatingChannel: false), .unavailable)

        let bare = try ParityServer(); bare.ownPair = nil
        let bareModel = try await makeModel(bare, selection: 25, unlock: false)
        XCTAssertEqual(bareModel.encryptionReadiness(creatingChannel: true), .setup)
        let denied = try ParityServer(); denied.ownPair = nil; denied.acl["channel_encryption"] = false
        let deniedModel = try await makeModel(denied, selection: 25, unlock: false)
        XCTAssertEqual(deniedModel.encryptionReadiness(creatingChannel: true), .unavailable)
    }
    func testAnEarlierUnconfirmedEncryptedChannelHasItsOwnExplanation() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25); server.dropReplyTo = "join"
        do { _ = try await model.createChannel(name: "Lost-channel", purpose: "", kind: .private, encrypted: true); XCTFail("Confirmed a lost join") } catch { }
        XCTAssertFalse(model.pendingEncryptedCreations.isEmpty); XCTAssertEqual(model.encryptionReadiness(creatingChannel: true), .pending)
        XCTAssertEqual(model.encryptionReadiness(creatingChannel: false), .ready, "A conversation does not depend on the earlier channel")
        let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: false), width: 520, height: 720)
        defer { screen.close() }
        try await screen.settle()
        XCTAssertTrue(screen.shows("Review the earlier encrypted channel in Pending actions before creating another one."))
        XCTAssertTrue(try screen.isEnabled("Pending actions")); XCTAssertFalse(try screen.isEnabled("Encrypt this channel"))
    }
    func testNewChannelUnlocksInPlaceAndKeepsTheForm() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25, unlock: false)
        let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: false, members: [20, 40]), width: 520, height: 720)
        defer { screen.close() }
        try await screen.settle()
        XCTAssertTrue(screen.shows("You will be asked for your encryption password first."))
        try await screen.press("Encrypt this channel"); _ = try await screen.sheet()
        XCTAssertTrue(screen.shows("Forgot password?"))
        try await screen.press("Cancel")
        try await screen.wait("The unlock window stayed open") { screen.window.attachedSheet == nil }
        try await screen.settle()
        XCTAssertFalse(try screen.isOn("Encrypt this channel"), "Cancelling leaves the switch off")
        XCTAssertFalse(screen.texts.contains { $0.hasPrefix("Removed because") })

        try await screen.press("Encrypt this channel"); _ = try await screen.sheet()
        try await screen.type(server.fixture.password, into: "Encryption password")
        try await screen.press("Unlock")
        try await screen.wait("Encryption did not turn on") { screen.window.attachedSheet == nil && (try? screen.isOn("Encrypt this channel")) == true }
        XCTAssertTrue(screen.shows("Project-planning")); XCTAssertTrue(screen.shows("Planning and decisions for the team"))
        XCTAssertTrue(screen.shows("Removed because they have not set up Chat encryption: Person 40"))
        XCTAssertTrue(screen.shows("1 selected"), "Person 20 stays chosen"); XCTAssertTrue(server.writes.isEmpty)
    }
    func testNewChannelSetsUpKeysInPlaceAndOffersTheKeyFile() async throws {
        let server = try ParityServer(); server.ownPair = nil
        let model = try await makeModel(server, selection: 25, unlock: false)
        let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: false, members: [20]), width: 520, height: 720)
        defer { screen.close() }
        try await screen.settle()
        try await screen.press("Encrypt this channel"); _ = try await screen.sheet()
        try await screen.wait("Setup did not load") { screen.shows("Set up encrypted conversations") }
        try await screen.type("Synthetic new password", into: "New encryption password")
        try await screen.type("Synthetic new password", into: "Confirm encryption password")
        try await screen.press("Set up encryption")
        try await screen.wait("The key file was not offered") { screen.shows("Save your private key") }
        XCTAssertTrue(screen.shows("Encryption is set up and unlocked on this Mac.")); XCTAssertTrue(try screen.isEnabled("Save private key…"))
        try await screen.press("Close")
        try await screen.wait("Encryption did not turn on") { screen.window.attachedSheet == nil && (try? screen.isOn("Encrypt this channel")) == true }
        XCTAssertTrue(screen.shows("Project-planning")); XCTAssertTrue(screen.shows("1 selected"))
        XCTAssertEqual(server.writes.map(\.method), ["set"], "Only the setup the person confirmed was sent")
        XCTAssertFalse(server.writes[0].fields.values.contains { $0.contains("Synthetic new password") })
    }
    func testNewConversationUnlocksInPlaceAndNamesPeopleWithoutKeys() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25, unlock: false), review = try await model.loadQuickSwitcher()
        let screen = ParityScreen(NativeNewConversationView.renderFixture(model: model, snapshot: review, selected: [20, 40], encrypted: false), width: 540, height: 680)
        defer { screen.close() }
        try await screen.settle()
        try await screen.press("Encrypted conversation"); _ = try await screen.sheet()
        try await screen.press("Cancel")
        try await screen.wait("The unlock window stayed open") { screen.window.attachedSheet == nil }
        try await screen.settle()
        XCTAssertTrue(screen.shows("2 selected")); XCTAssertFalse(try screen.isOn("Encrypted conversation")); XCTAssertTrue(model.conversationLibraryVisible)

        try await screen.press("Encrypted conversation"); _ = try await screen.sheet()
        try await screen.type(server.fixture.password, into: "Encryption password")
        try await screen.press("Unlock")
        try await screen.wait("Encryption did not turn on") { screen.window.attachedSheet == nil && (try? screen.isOn("Encrypted conversation")) == true }
        XCTAssertTrue(screen.shows("1 selected")); XCTAssertTrue(screen.shows("Removed because they have not set up Chat encryption: Person 40"))
        XCTAssertTrue(model.conversationLibraryVisible, "The form still covers the conversation"); XCTAssertTrue(server.writes.isEmpty)
    }
    func testNewConversationStillCoversTheChatAfterTheSetupWindowCloses() async throws {
        let server = try ParityServer(); server.ownPair = nil
        let model = try await makeModel(server, selection: 25, unlock: false), review = try await model.loadQuickSwitcher()
        let screen = ParityScreen(NativeNewConversationView.renderFixture(model: model, snapshot: review, selected: [20], encrypted: false), width: 540, height: 680)
        defer { screen.close() }
        try await screen.settle()
        try await screen.press("Encrypted conversation"); _ = try await screen.sheet()
        try await screen.press("Close")
        try await screen.wait("The setup window stayed open") { screen.window.attachedSheet == nil }
        try await screen.settle()
        XCTAssertFalse(try screen.isOn("Encrypted conversation"))
        XCTAssertTrue(screen.shows("1 selected"))
        XCTAssertTrue(model.conversationLibraryVisible, "The form still covers the conversation")
    }
    func testNewConversationStartsRightAfterEncryptionIsSetUpInTheForm() async throws {
        let server = try ParityServer(); server.ownPair = nil
        let model = try await makeModel(server, selection: 25, unlock: false), review = try await model.loadQuickSwitcher()
        let screen = ParityScreen(NativeNewConversationView.renderFixture(model: model, snapshot: review, selected: [30], encrypted: false), width: 540, height: 680)
        defer { screen.close() }
        try await screen.settle()
        try await screen.press("Encrypted conversation"); _ = try await screen.sheet()
        try await screen.wait("Setup did not load") { screen.shows("Set up encrypted conversations") }
        try await screen.type("Synthetic new password", into: "New encryption password")
        try await screen.type("Synthetic new password", into: "Confirm encryption password")
        try await screen.press("Set up encryption")
        try await screen.wait("Setup did not finish") { screen.shows("Save your private key") }
        try await screen.press("Close")
        try await screen.wait("Encryption did not turn on") { screen.window.attachedSheet == nil && (try? screen.isOn("Encrypted conversation")) == true }
        XCTAssertTrue(screen.shows("1 selected"), "The chosen person stays chosen")
        try await screen.press("Open conversation"); try await screen.sheet()
        XCTAssertEqual(server.writes.map(\.method), ["set"], "Nothing starts before the confirmation")
        try await screen.press("Start encrypted conversation")
        try await screen.wait("The conversation was not requested") { server.writes.map(\.method) == ["set", "initiate"] }
    }
    func testFormsStayUsableButHideEncryptionWhenItIsTurnedOffAndCloseWithTheAccount() async throws {
        let server = try ParityServer(); server.allowEncryption = false
        let model = try await makeModel(server, selection: 25, unlock: false)
        let hidden = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: false), width: 520, height: 720)
        defer { hidden.close() }
        try await hidden.settle(); XCTAssertFalse(hidden.shows("Encrypt this channel"))

        let other = try ParityServer(), signedIn = try await makeModel(other, selection: 25, unlock: false)
        let screen = ParityScreen(ParityForm(model: signedIn), width: 200, height: 100)
        defer { screen.close() }
        _ = try await screen.sheet()
        try await screen.press("Encrypt this channel"); try await screen.settle()
        XCTAssertTrue(screen.shows("Unlock encrypted conversations"))
        signedIn.signOutLocally()
        try await screen.wait("The form stayed open for another account") { screen.window.attachedSheet == nil }
    }

    // MARK: A wrong password while encryption is unlocked

    func testAWrongPasswordOrKeyFileKeepsAnUnlockedSessionAndItsDraft() async throws {
        let server = try ParityServer(), model = try await makeModel(server)
        model.draft = "Unsent encrypted text"
        XCTAssertThrowsError(try model.unlockEncryption(password: "An older password"))
        do { try await model.unlockEncryption(keyFile: URL(fileURLWithPath: "/synthetic/private.key"), scope: model.encryptionUnlockScope(), read: { _ in Data(repeating: 7, count: 32) }); XCTFail("Accepted another key") } catch { }
        XCTAssertTrue(model.encryptionUnlocked); XCTAssertTrue(model.canRead(23)); XCTAssertEqual(model.draft, "Unsent encrypted text")
        model.lockEncryption(reload: false)
        XCTAssertThrowsError(try model.unlockEncryption(password: "An older password"))
        XCTAssertFalse(model.encryptionUnlocked); XCTAssertFalse(model.canRead(23))
    }
    /// An archive from before an encryption reset is sealed for keys that no password opens any more.
    func testAnArchiveForFormerKeysAsksForAPasswordOnlyWhileEncryptionIsLocked() async throws {
        let former = try ChatEncryptionManagement.generateKeyPair(password: "An older password", confirmation: "An older password")
        for unlocked in [true, false] {
            let server = try ParityServer(), model = try await makeModel(server, unlock: unlocked)
            var source = server.channel(23, "Team", "private", encrypted: true)
            source["channel_key_enc"] = try ChatContentCrypto.wrapChannelKey(Data(repeating: 7, count: 32), publicKey: ChatContentCrypto.decodeBase64(former.public_key))
            server.archives = [["archive_id": 40, "post_start": 0, "post_end": 2000, "post_id_start": 0, "post_id_end": 2, "props": ["channel": source, "reason": "user_trigger", "trigger_user_id": 10] as [String: Any]]]
            if unlocked { model.draft = "Unsent encrypted text" }
            let screen = ParityScreen(NativeArchivesView(model: model, window: .conversation(.private, "Team")), width: 720, height: 650)
            defer { screen.close() }
            func period() -> String? { screen.texts.first { $0.hasPrefix("Open ") && $0 != "Open in new window" } }
            try await screen.wait("No archive period") { period() != nil }
            try await screen.press(XCTUnwrap(period()))
            if !unlocked {
                try await screen.sheet(); XCTAssertTrue(screen.shows("Unlock encrypted conversations"))
                try model.unlockEncryption(password: server.fixture.password) // As from the chat window.
                try await screen.wait("The password window stayed open") { screen.window.attachedSheet == nil }
            }
            try await screen.wait("No explanation") { screen.shows("Could not unlock this archive period. Its encryption key may be unavailable.") }
            XCTAssertFalse(screen.hasSheet); XCTAssertTrue(model.encryptionUnlocked)
            if unlocked { XCTAssertEqual(model.draft, "Unsent encrypted text") }
        }
    }

    // MARK: A forgotten encryption password

    private func chatScreen(_ model: NativeChatPreviewModel) -> ParityScreen {
        ParityScreen(NativeChatPreviewView(model: model, appearancePreferences: NativeAppearancePreferences(defaults: nil)), width: 1120, height: 700)
    }
    func testForgottenPasswordLeadsFromTheChatToTheResetReviewWithoutSendingAnything() async throws {
        let server = try ParityServer(), model = try await makeModel(server, unlock: false)
        let screen = chatScreen(model)
        defer { screen.close() }
        try await screen.settle()
        try await screen.press("Unlock encrypted conversations"); _ = try await screen.sheet()
        try await screen.press("Forgot password?")
        try await screen.wait("The reset steps did not open") { screen.shows("Reset encryption keys") }
        XCTAssertTrue(screen.shows("Earlier encrypted history is not recovered by a reset")); XCTAssertFalse(try screen.isEnabled("Review reset…"))
        XCTAssertTrue(server.writes.isEmpty)
        try await screen.press("Keep existing keys"); try await screen.settle()
        XCTAssertTrue(screen.shows("Encryption is set up"))
        try await screen.press("Refresh"); try await screen.wait("Refreshing failed") { screen.shows("Encryption is set up") }
        XCTAssertFalse(screen.shows("Review reset…"), "The reset opens by itself only once")
    }
    func testUnlockWindowHasNoResetRouteUnlessItIsGivenOne() async throws {
        let model = try await makeModel(ParityServer(), unlock: false)
        for route in [true, false] {
            let screen = ParityScreen(NativeEncryptionUnlockView(model: model, forgotPassword: route ? { } : nil), width: 460, height: 420)
            defer { screen.close() }
            try await screen.settle(); XCTAssertEqual(screen.shows("Forgot password?"), route)
        }
    }

    func testUnconfirmedArchiveStopsBeforeInviting() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25); server.hidesArchive = true; server.dropReplyTo = "archive"
        let review = try await model.invitationSnapshot(channelID: 25)
        do { try await model.archiveThenInvite([30], channelID: 25, reviewed: review); XCTFail("Invited without a confirmed archive") }
        catch { XCTAssertTrue(error.localizedDescription.hasSuffix("No one was added."), error.localizedDescription) }
        XCTAssertEqual(server.writes.map(\.method), ["archive"]); XCTAssertEqual(server.members[25], [10, 20])
        XCTAssertFalse(model.offersHistoryHiding(try channel(25, model)), "A pending archive must be checked first")
        do { try await model.archiveThenInvite([30], channelID: 25, reviewed: review); XCTFail("Repeated the archive") } catch { }
        XCTAssertEqual(server.writes.count, 1)
    }
    func testAnAcceptedArchiveThatIsNotListedYetStillLetsPeopleIn() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25); server.hidesArchive = true
        let review = try await model.invitationSnapshot(channelID: 25)
        try await model.archiveThenInvite([30], channelID: 25, reviewed: review)
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"]); XCTAssertEqual(server.members[25], [10, 20, 30])
    }
    func testAnImpossibleInvitationLeavesHistoryAlone() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        let review = try await model.invitationSnapshot(channelID: 25)
        server.members[25] = [10, 20, 30]
        do { try await model.archiveThenInvite([30], channelID: 25, reviewed: review); XCTFail("Archived for someone already in the channel") } catch { }
        XCTAssertTrue(server.writes.isEmpty)
    }
    func testAFailedInvitationAfterArchivingSaysWhatHappened() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25); server.refuse = ["invite": 105]
        let review = try await model.invitationSnapshot(channelID: 25)
        do { try await model.archiveThenInvite([30], channelID: 25, reviewed: review); XCTFail("Accepted a refused invitation") }
        catch { XCTAssertTrue(error is ChatHistoryArchivedError); XCTAssertTrue(error.localizedDescription.hasPrefix("Earlier messages were archived")) }
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"])
    }
    func testGuestInvitationCanHideHistoryFirst() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        model.guestManagement.activate(scope: String(repeating: "a", count: 64))
        let list = try await model.loadChannelGuests(channelID: 25), change = ChatGuestChange.invite(email: "new@example.invalid", expireAt: 0, language: "enu")
        server.hidesArchive = true; server.dropReplyTo = "archive"
        do { _ = try await model.archiveThenInviteGuest(change, original: list); XCTFail("Invited a guest without a confirmed archive") } catch { }
        XCTAssertEqual(server.writes.map(\.method), ["archive"])
        server.hidesArchive = false; server.dropReplyTo = nil; _ = try await model.checkHistoryArchive(channelID: 25)
        do { _ = try await model.archiveThenInviteGuest(.invite(email: "old@example.invalid", expireAt: 0, language: "enu"), original: list); XCTFail("Archived for an existing guest") } catch { }
        XCTAssertEqual(server.writes.count, 1)
        server.latestPost[25] = 210
        let after = try await model.archiveThenInviteGuest(change, original: list)
        XCTAssertEqual(server.writes.map(\.method), ["archive", "archive", "register"]); XCTAssertTrue(after.guests.contains { $0.email == "new@example.invalid" })
    }

    // MARK: Converting conversations

    func testConvertingKeepsDeactivatedMembersAndAddsPeopleSeparately() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 26)
        let review = try await model.loadPromotionSnapshot(channelID: 26)
        XCTAssertEqual(review.memberIDs, [10, 20, 50]); XCTAssertEqual(review.unavailableIDs, [50])
        XCTAssertTrue(model.peopleLeftOut(of: review, mode: .convert).isEmpty); XCTAssertEqual(model.peopleLeftOut(of: review, mode: .newChannel), [50])
        let draft = ChatChannelPromotionDraft(name: "Project-team", mode: .convert, addedMemberIDs: [30])
        _ = try await renderEvidence(NativeChannelPromotionView.renderFixture(model: model, snapshot: review, draft: draft, reviewing: true), name: "convert-review", width: 550, height: 520)
        let outcome = try await model.convertConversation(review, draft: draft)
        XCTAssertNil(outcome.addFailure); XCTAssertEqual(outcome.channel.id, 26); XCTAssertEqual(outcome.channel.type, "private")
        XCTAssertEqual(server.writes.map(\.method), ["promote", "invite"]); XCTAssertEqual(server.writes.last?.fields["user_ids"], "[30]"); XCTAssertTrue(model.pendingPromotions.isEmpty)
    }
    func testAFailedAdditionDoesNotReportAFailedConversion() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 26); server.refuse = ["invite": 105]
        let review = try await model.loadPromotionSnapshot(channelID: 26)
        let outcome = try await model.convertConversation(review, draft: .init(name: "Project-team", mode: .convert, addedMemberIDs: [30]))
        XCTAssertNotNil(outcome.addFailure); XCTAssertEqual(outcome.channel.type, "private"); XCTAssertTrue(model.pendingPromotions.isEmpty); XCTAssertNil(model.pendingInvitations[26])
    }
    func testNewChannelFromAConversationInvitesAvailableMembersAndExtras() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 26)
        let review = try await model.loadPromotionSnapshot(channelID: 26)
        let outcome = try await model.convertConversation(review, draft: .init(name: "Project-team", mode: .newChannel, addedMemberIDs: [30]))
        XCTAssertNil(outcome.addFailure); XCTAssertEqual(server.writes.map(\.method), ["create", "join", "invite"])
        XCTAssertEqual(server.members[outcome.channel.id], [10, 20, 30]); XCTAssertEqual(server.members[26], [10, 20, 50])
    }
    func testEncryptedConversationConvertsInPlaceAndSharesItsKey() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 24)
        let review = try await model.loadPromotionSnapshot(channelID: 24)
        let outcome = try await model.convertConversation(review, draft: .init(name: "Secret-team", mode: .convert, addedMemberIDs: [30]))
        XCTAssertNil(outcome.addFailure); XCTAssertTrue(outcome.channel.encrypted)
        XCTAssertEqual(server.writes.map(\.method), ["promote", "invite"])
        let envelopes = try JSONDecoder().decode([String].self, from: Data(XCTUnwrap(server.writes.last?.fields["channel_key_encs"]).utf8))
        XCTAssertTrue(try opensWithPeerKey(envelopes.first, 30, server))
    }
    func testNewEncryptedChannelFromAnEncryptedConversationNeverUsesThePlainPath() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 24)
        let review = try await model.loadPromotionSnapshot(channelID: 24), draft = ChatChannelPromotionDraft(name: "Secret-team", mode: .newChannel, addedMemberIDs: [30])
        do { _ = try await model.promoteConversation(review, draft: draft); XCTFail("Made an unencrypted channel from an encrypted conversation") } catch { }
        XCTAssertTrue(server.writes.isEmpty)
        let outcome = try await model.convertConversation(review, draft: draft)
        XCTAssertNil(outcome.addFailure); XCTAssertTrue(outcome.channel.encrypted); XCTAssertEqual(model.selection, 24, "The form stays open until the people are added")
        XCTAssertEqual(server.writes.first?.fields["encrypted"], "true"); XCTAssertEqual(server.members[outcome.channel.id], [10, 20, 30])
    }
    func testSomeoneWhoLeftBeforeConfirmationStopsTheConversion() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 26)
        let review = try await model.loadPromotionSnapshot(channelID: 26); server.members[26] = [10, 20]
        do { _ = try await model.convertConversation(review, draft: .init(name: "Project-team", mode: .convert, addedMemberIDs: [30])); XCTFail("Converted a changed conversation") } catch { }
        XCTAssertTrue(server.writes.isEmpty)
    }
    func testEarlierConversionRecordsStillLoad() throws {
        let old = #"{"sourceID":26,"mode":"newChannel","memberIDs":[10,20],"detailsFingerprint":"\#(String(repeating: "a", count: 64))","operationID":"\#(UUID().uuidString)","createdAt":1000}"#
        let record = try JSONDecoder().decode(ChatChannelPromotionIntent.self, from: Data(old.utf8)); try record.validate()
        XCTAssertTrue(record.matchesTargetMembers([20, 10])); XCTAssertTrue(record.matchesSourceMembers([10, 20])); XCTAssertFalse(record.matchesTargetMembers([10]))
    }

    // MARK: Integrations

    func testAChannelMadeForAnIntegrationJoinsTheChoices() async throws {
        let model = try await makeModel(ParityServer()), team = try channel(25, model), other = try channel(26, model)
        let detail = try JSONDecoder().decode(ChatWebhookDetail.self, from: Data(#"{"user_id":300,"nickname":"Alerts","creator_id":10,"channel_id":26,"is_disabled":true,"token":"t"}"#.utf8))
        let snapshot = ChatWebhookSnapshot(detail: detail, kind: .incoming, catalogue: .init(entries: [], channels: [other], ownerID: 10, canCreate: true, commands: [7: "deploy"], accountGeneration: 3))
        let updated = snapshot.adding(team).adding(team)
        XCTAssertEqual(updated.catalogue.channels.map(\.id), [26, 25]); XCTAssertEqual(updated.catalogue.commands, [7: "deploy"]); XCTAssertEqual(updated.catalogue.accountGeneration, 3)
        XCTAssertEqual(ChatWebhookDraft(updated.detail), ChatWebhookDraft(snapshot.detail), "Adding a choice saves nothing")
    }

    // MARK: Forms on screen

    func testCreatingAChannelFromAnIntegrationKeepsItsFormUntilItFinishes() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        let detail = try JSONDecoder().decode(ChatWebhookDetail.self, from: Data(#"{"user_id":300,"nickname":"Alerts","creator_id":10,"channel_id":25,"is_disabled":true}"#.utf8))
        let catalogue = ChatWebhookCatalogue(entries: [], channels: [try channel(25, model)], ownerID: 10, canCreate: true, commands: [:], accountGeneration: model.accountGeneration)
        let screen = ParityScreen(NativeWebhooksView.renderFixture(model: model, kind: .incoming, snapshot: .init(detail: detail, kind: .incoming, catalogue: catalogue)), width: 640, height: 800)
        defer { screen.close() }
        try await screen.press("Create a new channel…")
        try await screen.sheet(); let sheet = try XCTUnwrap(screen.window.attachedSheet)
        try await screen.type("From-integration", into: "Channel name")
        model.liveStatus = .reconnecting; try await screen.settle()
        XCTAssertTrue(screen.window.attachedSheet === sheet, "A brief disconnection keeps what was typed")
        model.liveStatus = .live
        try await screen.press("Create channel")
        try await screen.wait("The form did not close") { screen.window.attachedSheet == nil }
        try await screen.settle()
        XCTAssertNil(screen.window.attachedSheet, "No second form appears"); XCTAssertEqual(server.writes.map(\.method), ["create", "join"])
        XCTAssertTrue(screen.shows("From-integration"), "The new channel is chosen in the integration"); XCTAssertEqual(model.selection, 25)
    }
    func testANewEncryptedChannelIsNotMadeWhenItsPeopleCannotBeAdded() async throws {
        let server = try ParityServer(); server.acl["channel_invite"] = false
        let model = try await makeModel(server, selection: 24), review = try await model.loadPromotionSnapshot(channelID: 24)
        let draft = ChatChannelPromotionDraft(name: "Secret-team", mode: .newChannel)
        do { _ = try await model.convertConversation(review, draft: draft); XCTFail("Made a channel without its people") }
        catch { XCTAssertEqual(error.localizedDescription, "Your account cannot add people to channels, so a new channel with these people cannot be created.") }
        XCTAssertTrue(server.writes.isEmpty)
        for (source, reviewing, mode, enabled) in [(Int64(24), true, ChatChannelPromotionMode.newChannel, false), (24, false, .newChannel, false), (24, true, .convert, true)] {
            model.selection = source; model.loadSelection(); await model.historyTask?.value
            let screen = ParityScreen(NativeChannelPromotionView.renderFixture(model: model, snapshot: review, draft: .init(name: "Secret-team", mode: mode), reviewing: reviewing), width: 550, height: 620)
            defer { screen.close() }
            try await screen.settle()
            XCTAssertEqual(try screen.isEnabled(reviewing ? mode.title : "Review change"), enabled)
            XCTAssertEqual(screen.shows("Your account cannot add people to channels, so a new channel with these people cannot be created."), !enabled)
        }
        // Someone alone in a conversation has nobody to invite.
        server.members[24] = [10]
        let alone = try await model.loadPromotionSnapshot(channelID: 24), outcome = try await model.convertConversation(alone, draft: draft)
        XCTAssertNil(outcome.addFailure); XCTAssertEqual(server.writes.map(\.method), ["create", "join"])
    }
    func testAnOversizedGroupIsOfferedAChannelOnlyWhenItsPeopleCanBeAdded() async throws {
        for allowed in [true, false] {
            let server = try ParityServer(); server.acl["channel_invite"] = allowed; server.extraPeople = Array(60...68)
            let model = try await makeModel(server, selection: 25), review = try await model.loadQuickSwitcher()
            let screen = ParityScreen(NativeNewConversationView.renderFixture(model: model, snapshot: review, selected: Set(60...68), encrypted: false), width: 540, height: 680)
            defer { screen.close() }
            try await screen.settle()
            try await screen.press("Open conversation")
            try await screen.sheet()
            XCTAssertEqual(screen.shows("Create private channel…"), allowed)
            XCTAssertEqual(screen.shows("Conversations are limited to 9 people, including you. You can create a private channel with the people you selected instead."), allowed)
            XCTAssertEqual(screen.shows("Conversations are limited to 9 people, including you. Choose fewer people to continue."), !allowed)
        }
    }
    func testPeopleWhoCannotBeAddedAreNamedAndConfirmedBeforeCreation() async throws {
        let server = try ParityServer(); server.acl["channel_invite"] = false
        let model = try await makeModel(server, selection: 25)
        let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: false, members: [20, 30]), width: 520, height: 720)
        defer { screen.close() }
        try await screen.settle()
        XCTAssertTrue(screen.shows("Your account cannot add people to channels, so these people won’t be added: Person 20, Person 30"))
        try await screen.press("Create channel")
        try await screen.sheet()
        XCTAssertTrue(server.writes.isEmpty, "Nothing is created before the confirmation")
        try await screen.press("Create without them")
        try await screen.wait("The channel was not created") { server.writes.count == 2 && !model.channelManagementBusy }
        XCTAssertEqual(server.writes.map(\.method), ["create", "join"])
    }
    func testAPurposeWithSeveralLinesIsSentUnchangedAndReturnDoesNotSubmit() async throws {
        for encrypted in [false, true] {
            let server = try ParityServer(), model = try await makeModel(server)
            let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: encrypted), width: 520, height: 780)
            defer { screen.close() }
            try await screen.settle()
            XCTAssertTrue(screen.shows("35 / 256"))
            try await screen.typePurpose(["First line", nil, "Second line"])
            XCTAssertTrue(server.writes.isEmpty, "Return starts a new line")
            let editor = try XCTUnwrap(screen.purposeEditor)
            editor.doCommand(by: #selector(NSResponder.insertTab(_:))); try await screen.settle()
            XCTAssertEqual(editor.string, "First line\nSecond line"); XCTAssertFalse(screen.window.firstResponder === editor, "Tab moves on")
            _ = try await renderEvidence(NativeCreateChannelView.renderFixture(model: model, encrypted: encrypted), name: "channels-create-\(encrypted ? "encrypted" : "plain")", width: 520, height: 780)
            try await screen.press("Create channel")
            try await screen.wait("The channel was not made") { server.writes.contains { $0.method == "create" } }
            XCTAssertEqual(server.writes.first { $0.method == "create" }?.string("purpose"), "First line\nSecond line")
        }
    }
    func testAnOverlongPurposeCannotBeSubmitted() async throws {
        let server = try ParityServer(), model = try await makeModel(server)
        let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: false), width: 520, height: 780)
        defer { screen.close() }
        try await screen.settle()
        try await screen.typePurpose([String(repeating: "a", count: 257)])
        XCTAssertTrue(screen.shows("257 / 256")); XCTAssertFalse(try screen.isEnabled("Create channel"))
    }
    func testAPurposeWithSeveralLinesIsKeptWhenConverting() async throws {
        for (source, mode, method) in [(Int64(26), ChatChannelPromotionMode.convert, "promote"), (24, .convert, "promote"), (24, .newChannel, "create")] {
            let server = try ParityServer(), model = try await makeModel(server, selection: source), review = try await model.loadPromotionSnapshot(channelID: source)
            let screen = ParityScreen(NativeChannelPromotionView.renderFixture(model: model, snapshot: review, draft: .init(name: "Project-team", mode: mode), reviewing: false), width: 550, height: 760)
            defer { screen.close() }
            try await screen.settle()
            try await screen.typePurpose(["First line", nil, "Second line"])
            _ = try await renderEvidence(NativeChannelPromotionView.renderFixture(model: model, snapshot: review, draft: .init(name: "Project-team", purpose: "First line\nSecond line", mode: mode), reviewing: false), name: "channels-convert", width: 550, height: 760)
            try await screen.press("Review change"); try await screen.settle()
            XCTAssertTrue(screen.shows("First line\nSecond line")); XCTAssertTrue(server.writes.isEmpty)
            try await screen.press(mode.title)
            try await screen.wait("The conversation was not converted") { screen.shows("The channel details and members match your review.") }
            XCTAssertEqual(server.writes.first { $0.method == method }?.string("purpose"), "First line\nSecond line")
        }
    }
    func testARefusedRemovalIsExplainedAndALostReplyIsNotRepeated() async throws {
        for lost in [false, true] {
            let server = try ParityServer(); server.acl["channel_kick"] = true; server.channels[2]["creator_id"] = 20
            if lost { server.dropReplyTo = "kick" } else { server.refuse = ["kick": 404] }
            let model = try await makeModel(server, selection: 25)
            let screen = ParityScreen(NativeConversationMembersView.renderFixture(model: model, channel: try channel(25, model), removing: try user(20, model)), width: 460, height: 460)
            defer { screen.close() }
            _ = try await screen.sheet()
            XCTAssertTrue(screen.shows("Remove Person 20 from Team?"))
            XCTAssertTrue(server.writes.isEmpty)
            try await screen.press("Remove")
            let expected = lost ? "Removal could not be confirmed. Refresh the member list before trying again." : "Person 20 was not removed. You do not have permission to do this."
            try await screen.wait("No explanation") { screen.window.attachedSheet == nil && screen.shows(expected) }
            XCTAssertEqual(screen.shows("2 members"), !lost, "A refusal leaves the list in place")
            try await screen.settle()
            XCTAssertEqual(server.writes.map(\.method), ["kick"])
        }
    }
    func testReturnInThePeopleSearchDoesNotCreateTheChannel() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: false), width: 520, height: 720)
        defer { screen.close() }
        try await screen.settle()
        try await screen.type("Person 2", into: "Find a person")
        try screen.pressReturn(); try await screen.settle()
        XCTAssertTrue(server.writes.isEmpty, "Return in the search created the channel")
        try await screen.type("Project-team", into: "Channel name")
        try screen.pressReturn()
        try await screen.wait("Return elsewhere still creates the channel") { server.writes.count == 2 && !model.channelManagementBusy }
    }
    func testReturnInThePeopleSearchDoesNotAddAnyoneYet() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        let review = try await model.invitationSnapshot(channelID: 25)
        let screen = ParityScreen(NativeAddMembersView.renderFixture(model: model, snapshot: review, selected: [30], error: nil), width: 540, height: 600)
        defer { screen.close() }
        try await screen.settle()
        try await screen.type("Person", into: "Find a person")
        try screen.pressReturn(); try await screen.settle()
        XCTAssertTrue(server.writes.isEmpty, "Return in the search added someone")
        screen.window.makeFirstResponder(nil); try await screen.settle()
        try screen.pressReturn()
        try await screen.wait("Return elsewhere still adds people") { server.members[25] == [10, 20, 30] }
    }
    func testACheckedArchiveLetsTheInvitationContinueWithoutAnotherArchive() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25); server.hidesArchive = true; server.dropReplyTo = "archive"
        let review = try await model.invitationSnapshot(channelID: 25)
        let screen = ParityScreen(NativeAddMembersView.renderFixture(model: model, snapshot: review, selected: [30], error: nil), width: 540, height: 600)
        defer { screen.close() }
        try await screen.settle()
        try await screen.press("Hide earlier messages from new members")
        try await screen.press("Add people")
        try await screen.sheet()
        try await screen.press("Archive and add")
        try await screen.wait("The archive was not left unconfirmed") { model.pendingHistoryArchives[25] != nil && !model.channelManagementBusy }
        try await screen.settle()
        XCTAssertFalse(try screen.isEnabled("Add people")); XCTAssertFalse(screen.shows("Earlier messages are now archived. You can add people."))
        server.hidesArchive = false; server.dropReplyTo = nil
        _ = try await model.checkHistoryArchive(channelID: 25); await model.historyTask?.value
        try await screen.settle()
        XCTAssertTrue(screen.shows("Earlier messages are now archived. You can add people.")); XCTAssertTrue(try screen.isEnabled("Add people"))
        XCTAssertFalse(screen.texts.contains { $0.hasSuffix("No one was added.") }, "The earlier failure no longer applies")
        try await screen.press("Add people")
        try await screen.wait("The person was not added") { server.members[25] == [10, 20, 30] }
        XCTAssertEqual(server.writes.map(\.method), ["archive", "invite"])
    }
    func testLosingEncryptionClosesTheReviewInsteadOfCreatingAPlainChannel() async throws {
        for locks in [true, false] {
            let server = try ParityServer(), model = try await makeModel(server)
            let screen = ParityScreen(NativeCreateChannelView.renderFixture(model: model, encrypted: true, members: [20]), width: 520, height: 720)
            defer { screen.close() }
            try await screen.settle()
            try await screen.press("Create channel")
            try await screen.sheet()
            XCTAssertTrue(screen.shows("This channel will be encrypted. These people will be added and may be notified: Person 20"))
            if locks { model.lockEncryption(reload: false) }
            else { model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_encryption": .bool(false)]))) }
            try await screen.wait("The review stayed open") { screen.window.attachedSheet == nil }
            try await screen.settle()
            XCTAssertTrue(screen.shows("Encryption is no longer available, so this channel won’t be encrypted. Review your choices before creating it."))
            XCTAssertTrue(server.writes.isEmpty)
        }
    }
}

/// Shows a form in an invisible window and uses it through accessibility.
private struct ParityForm: View {
    let model: NativeChatPreviewModel
    @State private var shown = false
    var body: some View {
        Color.clear.onAppear { shown = true }.sheet(isPresented: $shown) { NativeCreateChannelView.renderFixture(model: model, encrypted: false) }
    }
}

@MainActor private final class ParityScreen {
    let window: NSWindow
    init<V: View>(_ view: V, width: CGFloat, height: CGFloat) {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        window.contentView = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true)); window.orderBack(nil)
    }
    func close() {
        while let sheet = front.sheetParent == nil ? nil : front { sheet.sheetParent?.endSheet(sheet); sheet.orderOut(nil) }
        window.orderOut(nil); window.contentView = nil; window.close()
    }
    /// The window that takes input now: the innermost sheet, or the form itself.
    private var front: NSWindow { var value = window; while let sheet = value.attachedSheet { value = sheet }; return value }
    private var elements: [AnyObject] { front.contentView.map(AccessibilityReader.elements) ?? [] }
    private func names(_ item: AnyObject) -> [String] { AccessibilityReader.names(item) }
    var texts: [String] { elements.flatMap(names) }
    /// A real mouse click, in points from the top left of the front window.
    func click(_ x: CGFloat, _ y: CGFloat) throws { try autoreleasepool { try sendClick(x, y) } }
    private func sendClick(_ x: CGFloat, _ y: CGFloat) throws {
        let point = NSPoint(x: x, y: (front.contentView?.bounds.height ?? 0) - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            front.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: front.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
    }
    func shows(_ text: String) -> Bool { texts.contains(text) }
    private func control(_ label: String) throws -> AnyObject {
        try XCTUnwrap(elements.first { [.button, .checkBox, .link].contains($0.accessibilityRole?()) && names($0).contains(label) }, "No control named \(label) in \(texts)")
    }
    func isEnabled(_ label: String) throws -> Bool { try control(label).isAccessibilityEnabled?() == true }
    func settle() async throws { for _ in 0..<5 { autoreleasepool { front.contentView?.layoutSubtreeIfNeeded() }; await pump(0.05) } }
    /// Runs the main loop with its own autorelease pool, as each event of a running app does.
    /// Without it, a sheet that had its own sheet does not end its view after closing.
    func pump(_ seconds: TimeInterval) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.resume() }
        }
    }
    func isOn(_ label: String) throws -> Bool {
        let value: Any? = try control(label).accessibilityValue?()
        return (value as? NSNumber)?.boolValue == true
    }
    func wait(_ problem: String, until ready: () -> Bool) async throws {
        for _ in 0..<150 { autoreleasepool { front.contentView?.layoutSubtreeIfNeeded() }; if autoreleasepool(invoking: ready) { return }; await pump(0.02) }
        XCTFail(problem)
    }
    var hasSheet: Bool { autoreleasepool { window.attachedSheet != nil } }
    func sheet() async throws {
        try await wait("No sheet appeared") { window.attachedSheet != nil }
        autoreleasepool { window.attachedSheet?.alphaValue = 0 }; try await settle(); XCTAssertTrue(hasSheet)
    }
    func press(_ label: String) async throws {
        try await wait("\(label) stayed disabled") { autoreleasepool { shows(label) && (try? isEnabled(label)) == true } }
        try autoreleasepool { _ = try control(label).accessibilityPerformPress?() }; await Task.yield() // An alert's button answers false even when it was pressed.
    }
    func type(_ text: String, into placeholder: String) async throws {
        func field(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == placeholder { return field }
            return view.subviews.lazy.compactMap(field).first
        }
        let target = try autoreleasepool { try XCTUnwrap(front.contentView.flatMap(field), placeholder) }
        try autoreleasepool {
            XCTAssertTrue(front.makeFirstResponder(target))
            let editor = try XCTUnwrap(target.currentEditor() as? NSTextView); editor.selectAll(nil); editor.insertText(text, replacementRange: editor.selectedRange())
        }
        try await settle()
    }
    var purposeEditor: NSTextView? {
        func editor(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.accessibilityLabel()?.lowercased().hasSuffix("channel purpose") == true { return text }
            return view.subviews.lazy.compactMap(editor).first
        }
        return front.contentView.flatMap(editor)
    }
    /// Replaces the purpose. Nil presses Return.
    func typePurpose(_ parts: [String?]) async throws {
        let editor = try XCTUnwrap(purposeEditor)
        XCTAssertTrue(front.makeFirstResponder(editor)); try await settle(); editor.selectAll(nil)
        for part in parts {
            if let part { editor.insertText(part, replacementRange: editor.selectedRange()) } else { try pressReturn() }
            try await settle()
        }
    }
    /// A Return key press as the app receives it: shortcuts first, then the focused field.
    func pressReturn() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: front.windowNumber,
                                                   context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        if !front.performKeyEquivalent(with: event) { front.sendEvent(event) }
    }
}

/// A small in-memory Synology Chat with encrypted, private and group conversations.
@MainActor private final class ParityServer {
    struct Write {
        let api: String, method: String, fields: [String: String]
        func string(_ key: String) -> String? { fields[key].flatMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) } }
    }
    let fixture: InvitationIntegrationFixture
    let peerPassword = "Synthetic peer password"
    var ownPair: ChatEncryptionKeyPair?
    var pairs: [Int64: ChatEncryptionKeyPair] = [:]
    var channels: [[String: Any]] = []
    var members: [Int64: [Int64]] = [23: [10, 20, 30], 24: [10, 20], 25: [10, 20], 26: [10, 20, 50]]
    var broken: [Int64: [Int64]] = [:]
    var acl = ["channel_create": true, "channel_public": true, "channel_invite": true, "channel_join": true, "channel_anonymous": true, "channel_archive": true, "channel_encryption": true, "guest_manage": true]
    var allowEncryption: Bool? = true
    var writes: [Write] = [], searches: [[String: String]] = []
    var refuse: [String: Int] = [:], dropReplyTo: String?, hidesArchive = false
    var archives: [[String: Any]] = [], latestPost: [Int64: Int64] = [25: 200]
    var guests: [[String: Any]] = [["guest_id": 9, "expire_at": 0, "status": "uninvited", "user_id": 0, "email": "old@example.invalid"]]
    var pinned = true
    var extraPeople: [Int64] = []
    /// Delays matching answers until this returns false.
    var holds: ((String, String) -> Bool)?
    var heldCount = 0

    init() throws {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        fixture = try JSONDecoder().decode(InvitationIntegrationFixture.self, from: Data(contentsOf: file))
        ownPair = .init(public_key: fixture.publicKey, private_key_enc: fixture.wrappedPrivateKey)
        for id in [Int64(20), 30] { pairs[id] = try ChatEncryptionManagement.generateKeyPair(password: peerPassword, confirmation: peerPassword) }
        channels = [channel(23, "Secret channel", "private", encrypted: true), channel(24, "", "anonymous", encrypted: true), channel(25, "Team", "private"), channel(26, "", "anonymous")]
    }
    func channel(_ id: Int64, _ name: String, _ type: String, encrypted: Bool = false) -> [String: Any] {
        var value: [String: Any] = ["channel_id": id, "name": name, "purpose": "", "type": type, "encrypted": encrypted, "unread": 0, "is_joined": true, "creator_id": 10]
        if encrypted { value["channel_key_enc"] = fixture.wrappedChannelKey }
        return value
    }
    var users: [[String: Any]] {
        [["user_id": 10, "username": "synthetic-self", "nickname": "Synthetic self", "type": "human", "human_type": "dsm", "user_props": ["key_pair": ["public_key": ownPair?.public_key ?? "", "private_key_enc": ownPair?.private_key_enc ?? ""]]]]
            + ([Int64(20), 30, 40, 50] + extraPeople).map { id in
                var user: [String: Any] = ["user_id": id, "username": "person-\(id)", "nickname": "Person \(id)", "type": "human", "human_type": "dsm", "is_disabled": id == 50]
                if let pair = pairs[id] { user["user_props"] = ["key_pair": ["public_key": pair.public_key]] }
                return user
            }
    }
    func posts(_ id: Int64) throws -> [[String: Any]] {
        guard id == 23 || id == 24 else {
            // Archiving empties the channel until something new arrives.
            guard let latest = latestPost[id], !archives.contains(where: { $0["post_id_end"] as? Int64 == latest }) else { return [] }
            return [["post_id": latest, "channel_id": id, "creator_id": 10, "message": "Synthetic", "type": "normal", "create_at": 1000]]
        }
        let key = try ChatContentCrypto.decodeBase64(fixture.channelKey)
        var first: [String: Any] = ["post_id": 1, "channel_id": id, "creator_id": 10, "message": fixture.encryptedMessage, "type": "normal", "create_at": 1000]
        if pinned { first["last_pin_at"] = 2000 }
        return [first, ["post_id": 2, "channel_id": id, "creator_id": 20, "message": "", "type": "file", "create_at": 1500, "file_props": ["name": try ChatContentCrypto.encryptFilename("Synthetic plan.pdf", key: key), "size": 12]]]
    }
    /// Nil drops the connection after the write was applied.
    func reply(_ api: String, _ fields: [String: String]) throws -> [String: Any]? {
        let method = fields["method"] ?? "", id = fields["channel_id"].flatMap(Int64.init) ?? 0
        func ok(_ data: [String: Any] = [:]) -> [String: Any] { ["success": true, "data": data] }
        switch (api, method) {
        case (_, ""): return ["success": false, "error": ["code": 102]] // Static files, not a chat request.
        case ("SYNO.Chat.User", "list"): return ok(["users": users])
        case ("SYNO.Chat.Channel", "list"): return ok(["channels": channels.filter { ($0["is_joined"] as? Bool) != false || fields["is_joined"] == nil }])
        case ("SYNO.Chat.Channel.Member", "get"): return ok(["user_ids": members[id] ?? [], "broken_user_ids": broken[id] ?? []])
        case ("SYNO.Chat.Misc", "acl"): return ok(["acls": acl.map { ["acl_name": $0.key, "allow": $0.value] as [String: Any] }])
        case ("SYNO.Chat.Admin.Setting", _):
            var policy: [String: Any] = ["hide_post_url_preview": true, "file_size_limit": 0, "allow_guest": true]
            policy["allow_encryption"] = allowEncryption; return ok(policy)
        case ("SYNO.Chat.Post", "list"): return ok(["posts": try posts(id)])
        case ("SYNO.Chat.Post", "get"): return ok(["posts": try posts(23).filter { $0["post_id"] as? Int == 1 }])
        case ("SYNO.Chat.Post", "search"):
            searches.append(fields)
            let scope = try JSONDecoder().decode([Int64].self, from: Data((fields["in"] ?? "[]").utf8)).first ?? 0
            let rows = try posts(scope).filter { fields["has"]?.contains("pin") == true ? $0["last_pin_at"] != nil : $0["type"] as? String == "file" }
            return ok(["search_results": rows, "total": rows.count])
        case ("SYNO.Chat.Archive", "list_name"): return ok(["channel_names": ["Team"]])
        case ("SYNO.Chat.Archive", _): return ok(["archives": hidesArchive ? [] : archives])
        case ("SYNO.Chat.Channel.GuestUser", "list"): return ok(["guests": guests])
        default:
            writes.append(.init(api: api, method: method, fields: fields))
            if let code = refuse[method] { return ["success": false, "error": ["code": code]] }
            let result = try apply(method, id, writes[writes.count - 1])
            if dropReplyTo == method { return nil }
            return result.map { ok($0) } ?? ["success": false, "error": ["code": 102]]
        }
    }
    private func apply(_ method: String, _ id: Int64, _ write: Write) throws -> [String: Any]? {
        func edit(_ patch: [String: Any]) { channels = channels.map { $0["channel_id"] as? Int64 == id ? $0.merging(patch) { _, new in new } : $0 } }
        switch method {
        case "create":
            var made = channel(96, write.string("name") ?? "", write.string("type") ?? "private"); made["encrypted"] = write.fields["encrypted"] == "true"; made["is_joined"] = false; made["purpose"] = write.string("purpose") ?? ""
            channels.append(made); members[96] = []; return ["channel_id": 96]
        case "join": edit(["is_joined": true, "channel_key_enc": write.string("channel_key_enc") ?? ""]); members[id] = [10]; return [:]
        case "promote": edit(["type": "private", "name": write.string("name") ?? "", "purpose": write.string("purpose") ?? ""]); return [:]
        case "invite": members[id] = (members[id] ?? []) + (try JSONDecoder().decode([Int64].self, from: Data((write.fields["user_ids"] ?? "[]").utf8))); return [:]
        case "set": ownPair = .init(public_key: write.string("public_key") ?? "", private_key_enc: write.string("private_key_enc") ?? ""); return [:]
        case "rescue": broken[id]?.removeAll { String($0) == write.fields["user_id"] }; return [:]
        case "pin", "unpin": pinned = method == "pin"; return [:]
        case "set": edit(["name": write.string("name") ?? ""]); return [:]
        case "archive":
            let source = channels.first { $0["channel_id"] as? Int64 == id } ?? [:]
            archives.append(["archive_id": 26 + archives.count, "post_start": 0, "post_end": 2000 + archives.count, "post_id_start": 0, "post_id_end": latestPost[id] ?? 0, "props": ["channel": source, "reason": "user_trigger", "trigger_user_id": 10] as [String: Any]]); return [:]
        case "register": guests.append(["guest_id": 12, "expire_at": 0, "status": "uninvited", "user_id": 0, "email": write.string("email") ?? ""]); return [:]
        default: return nil
        }
    }
}

private final class ParityProtocol: URLProtocol {
    @MainActor static var server: ParityServer?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.url?.host == "parity.invalid" else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        let api = request.url!.lastPathComponent
        if request.url!.path.contains("SYNO.API.Info") {
            let names = ["SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Channel.Member", "SYNO.Chat.Channel.GuestUser", "SYNO.Chat.Misc", "SYNO.Chat.Channel.Named", "SYNO.Chat.Channel.Anonymous", "SYNO.Chat.Post", "SYNO.Chat.Post.Pin", "SYNO.Chat.Admin.Setting", "SYNO.Chat.Archive"]
            finish(["success": true, "data": Dictionary(uniqueKeysWithValues: names.map { ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 8, "requestFormat": "JSON"] as [String: Any]) })]); return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream { stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 4096); while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) } }
        var parts = URLComponents(); parts.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        let fields = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        @MainActor func answer() {
            if Self.server?.holds?(api, fields["method"] ?? "") == true {
                Self.server?.heldCount += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { MainActor.assumeIsolated { answer() } }
                return
            }
            guard let reply = try? Self.server?.reply(api, fields) else { self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
            self.finish(reply)
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { answer() } }
    }
    private func finish(_ value: [String: Any]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: value)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

/// Presents a sheet as the app does, so closing it really ends the view.
private struct SheetHost<Sheet: View>: View {
    let content: Sheet
    @State private var shown = true
    var body: some View { Color.clear.frame(width: 700, height: 760).sheet(isPresented: $shown) { content.environment(\.accessibilityEnabled, true) } }
}

@MainActor extension ChannelAndEncryptionParityTests {
    /// Drains autoreleased objects between steps, as a running app does after each event.
    /// Without this a sheet that showed another sheet never ends its view in a test.
    private func asRunningApp(_ body: @escaping @MainActor () async throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            RunLoop.main.add(Timer(timeInterval: 0, repeats: false) { _ in MainActor.assumeIsolated {
                var result: Result<Void, Error>?
                Task { @MainActor in do { try await body(); result = .success(()) } catch { result = .failure(error) } }
                while result == nil { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) } }
                done.resume(with: result!)
            } }, forMode: .common)
        }
    }
    private func clickNotification(_ model: NativeChatPreviewModel, channel: Int) throws {
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": "\(channel)", "nativePostID": "200"])))
    }

    /// Keys made on another device: the setup window finds them, and the unlock window follows.
    func testNewChannelUncoversTheChatAfterSetupAndUnlock() async throws { try await asRunningApp(newChannelUncoversTheChat) }
    private func newChannelUncoversTheChat() async throws {
        let server = try ParityServer(), pair = server.ownPair; server.ownPair = nil
        let model = try await makeModel(server, selection: 25, unlock: false); server.ownPair = pair
        let screen = ParityScreen(SheetHost(content: NativeCreateChannelView.renderFixture(model: model, encrypted: false, members: [20])), width: 700, height: 760)
        defer { screen.close() }
        try await screen.sheet(); XCTAssertFalse(model.conversationLibraryVisible)
        try await screen.press("Encrypt this channel")
        try await screen.wait("The keys were not found") { screen.shows("Encryption is set up") }
        try await screen.press("Close")
        try await screen.wait("The unlock window did not follow") { screen.shows("Unlock encrypted conversations") }
        for _ in 0..<4 { try await screen.settle() } // A closing sheet ends its view after its animation.
        try await screen.press("Cancel")
        try await screen.wait("The unlock window stayed open") { !screen.shows("Unlock encrypted conversations") }
        for _ in 0..<4 { try await screen.settle() }
        XCTAssertFalse(try screen.isOn("Encrypt this channel"))
        try await screen.press("Cancel")
        try await screen.wait("The form stayed open") { !screen.hasSheet }
        for _ in 0..<4 { try await screen.settle() }
        XCTAssertFalse(model.conversationLibraryVisible, "Messages in the open conversation can be marked as read again")
    }

    func testGuestInvitationThatArchivesFirstIsProtected() async throws { try await asRunningApp(guestInvitationThatArchivesFirst) }
    private func guestInvitationThatArchivesFirst() async throws {
        for held in ["archive-check", "archive"] {
            let server = try ParityServer(), model = try await makeModel(server, selection: 25)
            let screen = ParityScreen(SheetHost(content: NativeChannelGuestsView(model: model, channelID: 25)), width: 700, height: 760)
            defer { screen.close() }
            try await screen.sheet()
            try await screen.settle()
            try screen.click(570, 97) // Invite guest…
            try await screen.settle(); try await screen.settle()
            try await screen.type("new@example.invalid", into: "Guest email address")
            try await screen.press("Hide earlier messages from new members")
            try await screen.press("Send invitation")
            try await screen.settle()
            var holding = true
            server.holds = { api, method in holding && (held == "archive" ? method == "archive" : api == "SYNO.Chat.Archive") }
            try await screen.press("Archive and add")
            try await screen.wait("Nothing was held") { server.heldCount > 0 }
            XCTAssertEqual(model.unfinishedWork, .submission, held)
            try clickNotification(model, channel: 26)
            try await screen.settle()
            XCTAssertEqual(model.selection, 25, held)
            if held == "archive" { XCTAssertTrue(screen.hasSheet, "The guests sheet closed during the change") }
            for _ in 0..<6 { try await screen.settle() } // A closing sheet ends its view after its animation.
            holding = false
            for _ in 0..<4 { try await screen.settle() }
            XCTAssertEqual(server.writes.map(\.method), ["archive", "register"], held)
        }
    }

    func testStopWaitingEndsTheSubmission() async throws {
        let server = try ParityServer(); server.acl["channel_set"] = true
        let model = try await makeModel(server, selection: 25)
        let screen = ParityScreen(NativeChannelDetailsView(model: model, channelID: 25), width: 620, height: 570)
        defer { screen.close() }
        try await screen.settle()
        try await screen.type("Team-two", into: "Channel name")
        XCTAssertEqual(model.unfinishedWork, .form)
        var holding = true
        server.holds = { _, method in holding && method == "set" }
        try await screen.press("Save changes")
        try await screen.wait("Nothing was held") { server.heldCount > 0 }
        XCTAssertEqual(model.unfinishedWork, .submission)
        try await screen.press("Stop waiting")
        try await screen.settle(); holding = false; try await screen.settle()
        try clickNotification(model, channel: 26)
        try await screen.settle()
        XCTAssertFalse(model.channelManagementBusy)
        XCTAssertEqual(model.unfinishedWork, .form)
        XCTAssertEqual(model.waitingNotificationNotice, "A notification is waiting. Finish or close this to open it.")
    }

    /// Closes when the conversation changes, as the conversation window does.
    private struct PromotionHost: View {
        @ObservedObject var model: NativeChatPreviewModel
        let content: NativeChannelPromotionView
        @State private var shown = true
        var body: some View {
            Color.clear.frame(width: 700, height: 760).sheet(isPresented: $shown) { content.environment(\.accessibilityEnabled, true) }
                .onChange(of: model.selection) { _ in shown = false }
        }
    }
    func testOpenChannelReplacesTheWaitingNotification() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 24)
        let review = try await model.loadPromotionSnapshot(channelID: 24)
        let view = NativeChannelPromotionView.renderFixture(model: model, snapshot: review, draft: .init(name: "Project-team", mode: .newChannel), reviewing: true)
        let screen = ParityScreen(PromotionHost(model: model, content: view), width: 700, height: 760)
        defer { screen.close() }
        try await screen.sheet()
        var holding = true
        server.holds = { _, method in holding && method == "create" }
        try await screen.press("Create a new private channel")
        try await screen.wait("Nothing was held") { server.heldCount > 0 }
        try clickNotification(model, channel: 25)
        XCTAssertEqual(model.selection, 24)
        holding = false
        try await screen.wait("No result") { screen.shows("Private channel verified") }
        XCTAssertEqual(model.selection, 24)
        try await screen.press("Open channel")
        try await screen.wait("The sheet stayed open") { !screen.hasSheet }
        try await screen.settle(); try await screen.settle()
        XCTAssertEqual(model.selection, 96)
        XCTAssertNil(model.notificationRouting.pending)
    }
    /// An unencrypted source opens the new channel itself, which closes this form.
    func testPlainSourceNeverOffersOpenChannel() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 26)
        let review = try await model.loadPromotionSnapshot(channelID: 26)
        let view = NativeChannelPromotionView.renderFixture(model: model, snapshot: review, draft: .init(name: "Project-team", mode: .newChannel), reviewing: true)
        let screen = ParityScreen(PromotionHost(model: model, content: view), width: 700, height: 760)
        defer { screen.close() }
        try await screen.sheet()
        try await screen.press("Create a new private channel")
        try await screen.wait("The sheet stayed open") { !screen.hasSheet }
        XCTAssertEqual(model.selection, 96)
    }

    func testProfileCommandsShowTheWaitingNotification() async throws {
        for (text, kind, button) in [("/nickname Ann", ChatSlashCommand.Kind.nickname, "Edit display name…"), ("/photo", .photo, "Edit profile photo…")] {
            let server = try ParityServer(), model = try await makeModel(server, selection: 25)
            let name = String(text.dropFirst().split(separator: " ")[0])
            let request = NativeSlashCommandRequest(channel: try channel(25, model), rootID: nil, memberIDs: [10, 20],
                commands: [.init(name: name, description: name, usage: text, kind: kind, endpointFingerprint: nil)],
                initialText: text, originText: nil, accountGeneration: model.accountGeneration)
            let screen = ParityScreen(NativeSlashCommandView(model: model, request: request), width: 640, height: 640)
            defer { screen.close() }
            try await screen.settle()
            try await screen.press(button)
            try await screen.settle()
            XCTAssertEqual(model.unfinishedWork, .openEditor, text)
            XCTAssertFalse(model.hasUnsentDrafts, "\(text): nothing was changed in the editor")
            try clickNotification(model, channel: 26)
            try await screen.settle()
            XCTAssertEqual(model.selection, 25, text)
            let notice = try XCTUnwrap(model.waitingNotificationNotice)
            XCTAssertTrue(screen.shows(notice), "\(text) shows only \(screen.texts)")
        }
    }

    func testChosenPeopleAreProtectedWhileTheyAreAdded() async throws {
        let server = try ParityServer(), model = try await makeModel(server, selection: 25)
        let snapshot = try await model.invitationSnapshot(channelID: 25)
        let person = try XCTUnwrap(snapshot.users.first { $0.canStartConversation && !snapshot.members.contains($0.user_id) }).user_id
        for selected in [[], [person]] as [Set<Int64>] {
            let screen = ParityScreen(NativeAddMembersView.renderFixture(model: model, snapshot: snapshot, selected: selected, error: nil), width: 540, height: 600)
            defer { screen.close() }
            try await screen.settle()
            XCTAssertEqual(model.unfinishedWork, selected.isEmpty ? nil : .openEditor)
            guard !selected.isEmpty else { screen.close(); try await screen.settle(); continue }
            var holding = true
            server.holds = { _, method in holding && method == "invite" }
            try await screen.press("Add people")
            try await screen.wait("Nothing was held") { server.heldCount > 0 }
            XCTAssertEqual(model.unfinishedWork, .submission)
            try clickNotification(model, channel: 26); try await screen.settle()
            XCTAssertEqual(model.selection, 25)
            holding = false
            try await screen.wait("Nothing was added") { server.writes.map(\.method) == ["invite"] && !model.channelManagementBusy }
        }
    }
}
#endif
