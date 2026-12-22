import XCTest
@testable import SynologyChatNative

@MainActor final class ChatEncryptionRenewalTests: XCTestCase {
    private struct Fixture: Decodable {
        let password, publicKey, wrappedPrivateKey, wrappedChannelKey, channelKey: String
        var pair: ChatEncryptionKeyPair { .init(public_key: publicKey, private_key_enc: wrappedPrivateKey) }
    }
    private func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))))
    }
    private func model(_ f: Fixture) async throws -> NativeChatPreviewModel {
        let model = try await NativeEncryptionManagementFixture.makeModel(pair: f.pair)
        EncryptionManagementFixtureProtocol.renewalChannels = [.init(id: 24, wrappedKey: f.wrappedChannelKey), .init(id: 26, wrappedKey: f.wrappedChannelKey)]
        EncryptionManagementFixtureProtocol.renewalArchives = [.init(id: 4, wrappedKey: try ChatContentCrypto.wrapChannelKey(Data(repeating: 7, count: 32), publicKey: ChatContentCrypto.decodeBase64(f.publicKey)))]
        addTeardownBlock { @MainActor in model.signOutLocally() }; return model
    }
    private func backedUpReview(_ model: NativeChatPreviewModel, password: String) async throws -> ChatEncryptionRenewalReview {
        let review = try await model.prepareEncryptionRenewal(password: password)
        return try await backup(review, model: model, password: password)
    }
    private func backup(_ review: ChatEncryptionRenewalReview, model: NativeChatPreviewModel, password: String) async throws -> ChatEncryptionRenewalReview {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("private.key")
        let saved = try await model.saveEncryptionRenewalBackup(review, chooseDestination: { file })
        XCTAssertEqual(try NativeEncryptionKeyFile.load(file), try ChatContentCrypto.unlockPrivateKey(review.plan.original.private_key_enc, password: password))
        return try XCTUnwrap(saved)
    }
    private func bytes(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    private func channel(_ f: Fixture, id: Int64 = 24) -> [String: Any] {
        ["channel_id": id, "encrypted": true, "name": "Synthetic encrypted", "type": "private", "unread": 0, "channel_key_enc": f.wrappedChannelKey, "hide_global_at": 123]
    }
    override func tearDown() {
        EncryptionManagementFixtureProtocol.held = nil; EncryptionManagementFixtureProtocol.heldResponse = nil
        EncryptionManagementFixtureProtocol.observer = nil; super.tearDown()
    }
    func testStrictFullScopeDecodersRetainHiddenChannelsAndAllArchivePeriods() throws {
        let f = try fixture(), decoder = JSONDecoder()
        let channels = try decoder.decode(ChatEncryptionRenewal.ChannelList.self, from: bytes(["channels": [channel(f), channel(f, id: 26)], "total": 2, "has_more": false]))
        XCTAssertEqual(channels.envelopes.map(\.id), [24, 26]); XCTAssertEqual(channels.channels.count, 2)
        let periods: [[String: Any]] = [4, 5].map { ["archive_id": $0, "props": ["channel": channel(f)]] }
        let archives = try decoder.decode(ChatEncryptionRenewal.ArchiveList.self, from: bytes(["archives": periods]))
        XCTAssertEqual(archives.envelopes.map(\.id), [4, 5], "Two periods from one channel must not collapse")
        XCTAssertTrue(try decoder.decode(ChatEncryptionRenewal.ChannelList.self, from: bytes(["channels": []])).envelopes.isEmpty)
        XCTAssertTrue(try decoder.decode(ChatEncryptionRenewal.ArchiveList.self, from: bytes(["archives": []])).envelopes.isEmpty)
        var invalid = channel(f); invalid["encrypted"] = nil
        var noKey = channel(f); noKey["channel_key_enc"] = nil
        for object: [String: Any] in [["channels": [channel(f)], "total": 2], ["channels": [channel(f)], "has_more": true],
                                     ["channels": [channel(f)], "next_cursor": "next"], ["channels": [channel(f)], "offset": 0],
                                     ["channels": [channel(f), channel(f)]], ["channels": [invalid]], ["channels": NSNull()], [:]] {
            XCTAssertThrowsError(try decoder.decode(ChatEncryptionRenewal.ChannelList.self, from: bytes(object)))
        }
        XCTAssertEqual(try decoder.decode(ChatEncryptionRenewal.ChannelList.self, from: bytes(["channels": [noKey]])).envelopes, [.init(id: 24, wrappedKey: "")],
                       "A missing key is reported for review instead of hiding the whole list")
        for object: [String: Any] in [["archives": [periods[0], periods[0]]], ["archives": periods, "more": true],
                                     ["archives": [["archive_id": 1, "props": ["channel": ["channel_id": 24, "encrypted": false]]]]], ["archives": NSNull()], [:]] {
            XCTAssertThrowsError(try decoder.decode(ChatEncryptionRenewal.ArchiveList.self, from: bytes(object)))
        }
    }
    func testInventoryFingerprintIsOrderIndependentAndBindsEveryScopeAndEnvelope() throws {
        let f = try fixture(), one = ChatEncryptionManagement.Envelope(id: 24, wrappedKey: f.wrappedChannelKey), two = ChatEncryptionManagement.Envelope(id: 26, wrappedKey: f.wrappedChannelKey)
        let digest = try ChatEncryptionRenewal.fingerprint(channels: [one, two], archives: [one])
        XCTAssertEqual(digest, try ChatEncryptionRenewal.fingerprint(channels: [two, one], archives: [one]))
        XCTAssertNotEqual(digest, try ChatEncryptionRenewal.fingerprint(channels: [one], archives: [one, two]))
        XCTAssertNotEqual(digest, try ChatEncryptionRenewal.fingerprint(channels: [one, two], archives: []))
        XCTAssertThrowsError(try ChatEncryptionRenewal.fingerprint(channels: [one, one], archives: []))
        XCTAssertThrowsError(try ChatEncryptionRenewal.fingerprint(.init(channels: [], archives: [], isComplete: false)))
    }
    func testActualModelReviewsWithoutWriteThenMigratesEveryKeyWithExactOfficialRequest() async throws {
        let f = try fixture(), model = try await model(f)
        model.draft = "Keep ordinary unsent text"
        let initial = try await model.prepareEncryptionRenewal(password: f.password)
        XCTAssertFalse(initial.hasKeyBackup)
        let cancelled = try await model.saveEncryptionRenewalBackup(initial, chooseDestination: { nil })
        XCTAssertNil(cancelled)
        do { _ = try await model.changeEncryption(.renew(review: initial), original: initial.snapshot); XCTFail("Missing backup allowed renewal") } catch { }
        XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty)
        let review = try await backup(initial, model: model, password: f.password)
        XCTAssertEqual(review.channelCount, 2); XCTAssertEqual(review.archiveCount, 1)
        XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty)
        let after = try await model.changeEncryption(.renew(review: review), original: review.snapshot)
        XCTAssertEqual(EncryptionManagementFixtureProtocol.writes.count, 1)
        let fields = try XCTUnwrap(EncryptionManagementFixtureProtocol.writes.first)
        XCTAssertEqual(fields["method"], "update_key"); XCTAssertEqual(fields["version"], "2"); XCTAssertEqual(fields["conn_id"], #""synthetic-client-init-id""#)
        func decode<T: Decodable>(_ key: String, _ type: T.Type) throws -> T { try JSONDecoder().decode(type, from: Data(XCTUnwrap(fields[key]).utf8)) }
        XCTAssertEqual(try decode("channel_ids", [Int64].self), [24, 26]); XCTAssertEqual(try decode("archive_ids", [Int64].self), [4])
        XCTAssertEqual(try decode("channel_key_encs", [String].self), review.plan.channels.map(\.wrappedKey))
        XCTAssertEqual(try decode("archive_key_encs", [String].self), review.plan.archives.map(\.wrappedKey))
        XCTAssertNil(fields["password"]); XCTAssertNil(fields["passwd"])
        XCTAssertNotEqual(after.owner.pair.public_key, f.publicKey); XCTAssertFalse(model.encryptionUnlocked)
        XCTAssertEqual(model.draft, "Keep ordinary unsent text"); XCTAssertNil(model.encryptionChanges.pending)
        let secret = try ChatContentCrypto.unlockPrivateKey(after.owner.pair.private_key_enc, password: f.password)
        let publicKey = try ChatContentCrypto.decodeBase64(after.owner.pair.public_key)
        for entry in EncryptionManagementFixtureProtocol.renewalChannels {
            XCTAssertEqual(try ChatContentCrypto.unwrapChannelKey(entry.wrappedKey, publicKey: publicKey, privateKey: secret), try ChatContentCrypto.decodeBase64(f.channelKey))
        }
        XCTAssertEqual(try ChatContentCrypto.unwrapChannelKey(XCTUnwrap(EncryptionManagementFixtureProtocol.renewalArchives.first).wrappedKey, publicKey: publicKey, privateKey: secret), Data(repeating: 7, count: 32))
        try model.unlockEncryption(password: f.password); XCTAssertTrue(model.canRead(24), "Cached channel envelopes must be refreshed before unlock")
        let requests = EncryptionManagementFixtureProtocol.inventoryRequests
        let archives = requests.filter { $0["api"] == "SYNO.Chat.Archive" }
        XCTAssertEqual(archives.count, 3, "Review, preflight and canonical readback each read full archive inventory")
        for request in archives { XCTAssertEqual(request["type"], #""encrypted""#); XCTAssertNil(request["channel_name"]); XCTAssertNil(request["offset"]); XCTAssertNil(request["limit"]) }
    }
    func testWrongPasswordStopsAndOneUnreadableArchiveNeedsAcceptance() async throws {
        let f = try fixture(), model = try await model(f)
        do { _ = try await model.prepareEncryptionRenewal(password: "Incorrect synthetic password"); XCTFail() }
        catch ChatCryptoError.authenticationFailed { XCTAssertFalse(model.encryptionUnlocked) }
        let other = try ChatEncryptionManagement.generateKeyPair(password: f.password, confirmation: f.password)
        EncryptionManagementFixtureProtocol.renewalArchives = [.init(id: 4, wrappedKey: try ChatContentCrypto.wrapChannelKey(Data(repeating: 9, count: 32), publicKey: ChatContentCrypto.decodeBase64(other.public_key)))]
        let review = try await backedUpReview(model, password: f.password)
        XCTAssertEqual(review.omissions.map(\.id), [4]); XCTAssertFalse(review.isReadyToRenew)
        do { _ = try await model.changeEncryption(.renew(review: review), original: review.snapshot); XCTFail("Unreadable archive silently skipped") } catch { }
        XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty); XCTAssertNil(model.encryptionChanges.pending)
    }
    func testChangedInventoryCannotBorrowPreviouslyReviewedPlan() async throws {
        let f = try fixture(), model = try await model(f), review = try await backedUpReview(model, password: f.password)
        EncryptionManagementFixtureProtocol.renewalChannels.append(.init(id: 99, wrappedKey: f.wrappedChannelKey))
        do { _ = try await model.changeEncryption(.renew(review: review), original: review.snapshot); XCTFail() } catch { }
        XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty); XCTAssertNil(model.encryptionChanges.pending)
    }
    func testLockAndCancelledHeldPreflightPreventRenewalWrite() async throws {
        for lock in [false, true] {
            let f = try fixture(), model = try await model(f), review = try await backedUpReview(model, password: f.password)
            if lock {
                model.lockEncryption()
                do { _ = try await model.changeEncryption(.renew(review: review), original: review.snapshot); XCTFail() } catch { }
            } else {
                let held = expectation(description: "Renewal preflight held")
                EncryptionManagementFixtureProtocol.holdNextList = true
                EncryptionManagementFixtureProtocol.observer = { if $0 == "list" { held.fulfill() } }
                let task = Task { try await model.changeEncryption(.renew(review: review), original: review.snapshot) }
                await fulfillment(of: [held], timeout: 2); task.cancel()
                try XCTUnwrap(EncryptionManagementFixtureProtocol.held).finish(XCTUnwrap(EncryptionManagementFixtureProtocol.heldResponse))
                do { _ = try await task.value; XCTFail() } catch { }
            }
            XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty); XCTAssertNil(model.encryptionChanges.pending)
        }
    }
    func testPartialMigrationCannotConfirmAndFingerprintOnlyReceiptSurvivesRestartWithoutReplay() async throws {
        let f = try fixture(), model = try await model(f), review = try await backedUpReview(model, password: f.password)
        let scope = try XCTUnwrap(review.snapshot.accountScope), directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = ChatEncryptionChangeCoordinator(journal: .init(directory: directory)); coordinator.activate(scope: scope, ownerID: review.snapshot.owner.userID)
        let originalInventory = ChatEncryptionManagement.Inventory(channels: EncryptionManagementFixtureProtocol.renewalChannels, archives: EncryptionManagementFixtureProtocol.renewalArchives, isComplete: true)
        let desired = ChatEncryptionManagement.Inventory(channels: review.plan.channels, archives: review.plan.archives, isComplete: true)
        let partial = ChatEncryptionManagement.Inventory(channels: review.plan.channels, archives: originalInventory.archives, isComplete: true)
        let after = ChatEncryptionManagementSnapshot(owner: .init(userID: review.snapshot.owner.userID, pair: review.plan.replacement), accountGeneration: review.snapshot.accountGeneration, connectionID: review.snapshot.connectionID, accountScope: scope)
        var applied = false, writes = 0
        do {
            _ = try await coordinator.perform(.renew(review: review), original: review.snapshot,
                read: { applied ? after : review.snapshot }, dispatch: { _, _ in writes += 1; applied = true },
                readRenewalInventory: { _ in applied ? partial : originalInventory }, check: {})
            XCTFail("Pair-only acknowledgement confirmed a partial migration")
        } catch { }
        let receipt = try XCTUnwrap(coordinator.pending); XCTAssertEqual(receipt.kind, .renewal)
        let data = try Data(contentsOf: directory.appendingPathComponent(scope + ".json")), stored = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertLessThan(data.count, 1024)
        for secret in [f.password, f.publicKey, f.wrappedPrivateKey, f.wrappedChannelKey, review.plan.replacement.public_key, review.plan.replacement.private_key_enc] + review.plan.channels.map(\.wrappedKey) + review.plan.archives.map(\.wrappedKey) { XCTAssertFalse(stored.contains(secret)) }
        let restarted = ChatEncryptionChangeCoordinator(journal: .init(directory: directory)); restarted.activate(scope: scope, ownerID: after.owner.userID)
        XCTAssertEqual(restarted.pending, receipt)
        try restarted.reconcile(after); XCTAssertNotNil(restarted.pending)
        try restarted.reconcile(after, inventory: partial); XCTAssertNotNil(restarted.pending)
        do { _ = try await restarted.perform(.renew(review: review), original: review.snapshot, read: { after }, dispatch: { _, _ in writes += 1 }, check: {}); XCTFail() } catch { }
        try restarted.reconcile(after, inventory: desired); XCTAssertNil(restarted.pending); XCTAssertEqual(writes, 1)
    }
    func testRenewalWriterRejectsOtherPlansAndUnsupportedVersion() async throws {
        let f = try fixture(), model = try await model(f), review = try await backedUpReview(model, password: f.password)
        let api = try ChatAPIClient(session: NativeEncryptionManagementFixture.account.session, network: NativeEncryptionManagementFixture.network()); try await api.discover()
        let reset = try ChatEncryptionManagement.resetPlan(existing: f.pair, password: f.password, confirmation: f.password)
        let rewrap = try ChatEncryptionManagement.passwordRewrapPlan(existing: f.pair, oldPassword: f.password, password: f.password, confirmation: f.password)
        for plan in [reset, rewrap] { do { try await api.applyEncryptionRenewalPlan(plan, connectionID: "synthetic"); XCTFail() } catch { } }
        do { try await api.applyEncryptionRenewalPlan(review.plan, connectionID: nil); XCTFail() } catch { }
        EncryptionManagementFixtureProtocol.maximumUserVersion = 1
        let older = try ChatAPIClient(session: NativeEncryptionManagementFixture.account.session, network: NativeEncryptionManagementFixture.network()); try await older.discover()
        do { try await older.applyEncryptionRenewalPlan(review.plan, connectionID: "synthetic"); XCTFail() } catch ChatAPIError.unsupportedAPI { }
        XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty)
    }
    func testEncryptedDraftBlocksReviewWithoutLossAndEmptyCompleteInventoryCanRenew() async throws {
        let f = try fixture(), model = try await model(f)
        _ = try await model.prepareEncryptionRenewal(password: f.password)
        model.selection = 24; model.draft = "Keep this encrypted draft"
        do { _ = try await model.prepareEncryptionRenewal(password: f.password); XCTFail() } catch { }
        XCTAssertEqual(model.draft, "Keep this encrypted draft"); XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty)
        model.draft = ""; model.selection = 23
        EncryptionManagementFixtureProtocol.renewalChannels = []; EncryptionManagementFixtureProtocol.renewalArchives = []
        let review = try await backedUpReview(model, password: f.password)
        XCTAssertEqual(review.channelCount, 0); XCTAssertEqual(review.archiveCount, 0)
        _ = try await model.changeEncryption(.renew(review: review), original: review.snapshot)
        XCTAssertNil(model.encryptionChanges.pending); XCTAssertEqual(EncryptionManagementFixtureProtocol.writes.count, 1)
    }
}
