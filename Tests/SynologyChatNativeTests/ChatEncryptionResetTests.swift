import XCTest
@testable import SynologyChatNative

@MainActor final class ChatEncryptionResetTests: XCTestCase {
    private let password = "New synthetic reset password"
    private let scope = String(repeating: "a", count: 64)
    private struct Fixture: Decodable {
        let password, publicKey, wrappedPrivateKey, wrappedChannelKey: String
        var pair: ChatEncryptionKeyPair { .init(public_key: publicKey, private_key_enc: wrappedPrivateKey) }
    }
    private func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))))
    }
    private func snapshot(_ pair: ChatEncryptionKeyPair, owner: Int64 = 10, generation: Int = 4,
                          connection: String? = "synthetic-live-id", accountScope: String? = String(repeating: "a", count: 64)) -> ChatEncryptionManagementSnapshot {
        .init(owner: .init(userID: owner, pair: pair), accountGeneration: generation, connectionID: connection, accountScope: accountScope)
    }
    private func review(_ snapshot: ChatEncryptionManagementSnapshot) throws -> ChatEncryptionResetReview {
        try .init(snapshot: snapshot, accountLabel: "Synthetic account · fixture.invalid")
    }
    private func model(_ pair: ChatEncryptionKeyPair, connection: @escaping () -> String? = { "synthetic-live-id" }) async throws -> NativeChatPreviewModel {
        let model = try await NativeEncryptionManagementFixture.makeModel(pair: pair, connection: connection)
        addTeardownBlock { @MainActor in model.signOutLocally() }; return model
    }
    override func tearDown() {
        EncryptionManagementFixtureProtocol.held = nil; EncryptionManagementFixtureProtocol.heldResponse = nil
        EncryptionManagementFixtureProtocol.observer = nil; super.tearDown()
    }
    func testResetCreatesFreshPairWithoutOldPasswordAndDoesNotPreserveHistoryKeys() throws {
        let f = try fixture()
        let plan = try ChatEncryptionManagement.resetPlan(existing: f.pair, password: password, confirmation: password)
        XCTAssertEqual(plan.operation, .destructiveReset); XCTAssertNotEqual(plan.replacement.public_key, f.publicKey)
        XCTAssertTrue(plan.channels.isEmpty); XCTAssertTrue(plan.archives.isEmpty)
        try ChatEncryptionManagement.validateKeyPair(plan.replacement, password: password)
        let session = ChatEncryptionSession(); try session.unlock(plan.replacement, password: password)
        XCTAssertThrowsError(try session.validateChannelEnvelope(f.wrappedChannelKey), "Reset must not claim to recover old history")
        XCTAssertThrowsError(try ChatEncryptionManagement.resetPlan(existing: .init(public_key: "", private_key_enc: ""), password: password, confirmation: password))
        XCTAssertThrowsError(try ChatEncryptionManagement.resetPlan(existing: .init(public_key: "invalid", private_key_enc: "invalid"), password: password, confirmation: password))
        XCTAssertThrowsError(try ChatEncryptionManagement.resetPlan(existing: f.pair, password: password, confirmation: "Different password"))
        XCTAssertThrowsError(try ChatEncryptionManagement.initialPlan(existing: f.pair, password: password, confirmation: password))
    }
    func testReviewCannotBeBorrowedByAnotherServerOwnerConnectionGenerationOrKeyState() throws {
        let f = try fixture(), original = snapshot(f.pair), reviewed = try review(original)
        XCTAssertTrue(reviewed.matches(original)); XCTAssertEqual(reviewed.accountLabel, "Synthetic account · fixture.invalid")
        let rewrapped = try ChatEncryptionManagement.passwordRewrapPlan(existing: f.pair, oldPassword: f.password, password: password, confirmation: password).replacement
        for changed in [snapshot(f.pair, owner: 11), snapshot(f.pair, generation: 5), snapshot(f.pair, connection: "different"),
                        snapshot(f.pair, connection: nil), snapshot(f.pair, accountScope: String(repeating: "b", count: 64)), snapshot(rewrapped)] {
            XCTAssertFalse(reviewed.matches(changed))
        }
        for invalid in [snapshot(f.pair, connection: nil), snapshot(f.pair, connection: ""), snapshot(f.pair, connection: String(repeating: "x", count: 513)),
                        snapshot(f.pair, accountScope: nil), snapshot(f.pair, accountScope: "invalid"), snapshot(.init(public_key: "", private_key_enc: ""))] {
            XCTAssertThrowsError(try review(invalid))
        }
    }
    func testActualModelResetExactWireReadbackNewKeyLockAndOrdinaryDraftPreservation() async throws {
        let f = try fixture(), model = try await model(f.pair), original = try await model.loadEncryptionManagement()
        model.draft = "Keep ordinary unsent text"
        let after = try await model.changeEncryption(.reset(password: password, confirmation: password, review: review(original)), original: original)
        XCTAssertEqual(EncryptionManagementFixtureProtocol.writes.count, 1)
        let fields = try XCTUnwrap(EncryptionManagementFixtureProtocol.writes.first)
        XCTAssertEqual(fields["api"], "SYNO.Chat.User"); XCTAssertEqual(fields["method"], "update_key"); XCTAssertEqual(fields["version"], "2")
        XCTAssertEqual(fields["conn_id"], #""synthetic-live-id""#)
        XCTAssertEqual(fields["public_key"], String(data: try JSONEncoder().encode(after.owner.pair.public_key), encoding: .utf8))
        XCTAssertEqual(fields["private_key_enc"], String(data: try JSONEncoder().encode(after.owner.pair.private_key_enc), encoding: .utf8))
        for name in ["password", "passwd", "channel_ids", "channel_key_encs", "archive_ids", "archive_key_encs"] { XCTAssertNil(fields[name]) }
        XCTAssertNotEqual(after.owner.pair.public_key, f.publicKey); XCTAssertEqual(model.draft, "Keep ordinary unsent text")
        XCTAssertFalse(model.encryptionUnlocked); XCTAssertNil(model.encryptionChanges.pending)
        XCTAssertEqual(model.directory.first { $0.user_id == 10 }?.user_props?.email, "synthetic@example.invalid")
        try model.unlockEncryption(password: password); XCTAssertTrue(model.encryptionUnlocked)
        XCTAssertThrowsError(try model.unlockEncryption(password: f.password)); XCTAssertTrue(model.encryptionUnlocked, "The new keys stay open")
        model.lockEncryption(reload: false)
        do { try model.unlockEncryption(password: f.password); XCTFail("Old password unlocked fresh reset key") } catch { }
        XCTAssertFalse(model.encryptionUnlocked)
    }
    func testConfirmedResetOpensOnlyTheNewKeysForTheKeyFile() async throws {
        let f = try fixture(), model = try await model(f.pair), original = try await model.loadEncryptionManagement()
        let change = ChatEncryptionChange.reset(password: password, confirmation: password, review: try review(original))
        let after = try await model.changeEncryption(change, original: original)
        XCTAssertFalse(model.encryptionUnlocked); XCTAssertTrue(model.openNewKeys(change, confirmed: after))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("private.key")
        let saved = try await model.saveEncryptionKey(chooseDestination: { file }); XCTAssertTrue(saved)
        model.lockEncryption(reload: false)
        try await model.unlockEncryption(keyFile: file, scope: model.encryptionUnlockScope()); XCTAssertTrue(model.encryptionUnlocked)
        XCTAssertEqual(EncryptionManagementFixtureProtocol.writes.count, 1)
    }
    func testStaleResetReviewCannotResetNewlyReadKeyState() async throws {
        let f = try fixture(), model = try await model(f.pair), original = try await model.loadEncryptionManagement(), reviewed = try review(original)
        EncryptionManagementFixtureProtocol.pair = try ChatEncryptionManagement.generateKeyPair(password: password, confirmation: password)
        let fresh = try await model.loadEncryptionManagement()
        do { _ = try await model.changeEncryption(.reset(password: password, confirmation: password, review: reviewed), original: fresh); XCTFail() } catch { }
        XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty); XCTAssertNil(model.encryptionChanges.pending)
    }
    func testResetPreflightConnectionChangeAndSignOutPreventDispatch() async throws {
        for signOut in [false, true] {
            let f = try fixture(); var connection: String? = "synthetic-live-id"
            let model = try await model(f.pair, connection: { connection }), original = try await model.loadEncryptionManagement(), reviewed = try review(original)
            let held = expectation(description: "Reset preflight held")
            EncryptionManagementFixtureProtocol.holdNextList = true
            EncryptionManagementFixtureProtocol.observer = { if $0 == "list" { held.fulfill() } }
            let task = Task { try await model.changeEncryption(.reset(password: password, confirmation: password, review: reviewed), original: original) }
            await fulfillment(of: [held], timeout: 2)
            let request = try XCTUnwrap(EncryptionManagementFixtureProtocol.held), response = try XCTUnwrap(EncryptionManagementFixtureProtocol.heldResponse)
            if signOut { model.signOutLocally() } else { connection = "replacement-connection" }
            request.finish(response)
            do { _ = try await task.value; XCTFail("Retired reset dispatched") } catch { }
            XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty); XCTAssertNil(model.encryptionChanges.pending)
        }
    }
    func testEncryptedDraftBlocksResetWithoutDiscardOrReceipt() async throws {
        let f = try fixture(), model = try await model(f.pair), original = try await model.loadEncryptionManagement(), reviewed = try review(original)
        model.channels.append(try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":24,"name":"Synthetic encrypted","type":"private","encrypted":true,"unread":0}"#.utf8)))
        model.selection = 24; model.draft = "Do not discard my encrypted draft"
        do { _ = try await model.changeEncryption(.reset(password: password, confirmation: password, review: reviewed), original: original); XCTFail() } catch { }
        XCTAssertEqual(model.draft, "Do not discard my encrypted draft"); XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty)
        XCTAssertNil(model.encryptionChanges.pending)
    }
    func testResetWireIsIsolatedFromSetupRewrapRenewalAndUnsupportedVersion() async throws {
        let f = try fixture(), reset = try ChatEncryptionManagement.resetPlan(existing: f.pair, password: password, confirmation: password)
        EncryptionManagementFixtureProtocol.reset(pair: f.pair)
        let api = try ChatAPIClient(session: NativeEncryptionManagementFixture.account.session, network: NativeEncryptionManagementFixture.network())
        try await api.discover()
        do { try await api.applyEncryptionManagementPlan(reset, connectionID: "synthetic-live-id"); XCTFail() } catch ChatAPIError.unsupportedAPI { }
        let rewrap = try ChatEncryptionManagement.passwordRewrapPlan(existing: f.pair, oldPassword: f.password, password: password, confirmation: password)
        let renewal = try ChatEncryptionManagement.renewalPlan(existing: f.pair, oldPassword: f.password, password: password, confirmation: password, inventory: .init(channels: [], archives: [], isComplete: true))
        let setup = try ChatEncryptionManagement.initialPlan(existing: .init(public_key: "", private_key_enc: ""), password: password, confirmation: password)
        for invalid in [setup, rewrap, renewal] {
            do { try await api.applyEncryptionResetPlan(invalid, connectionID: "synthetic-live-id"); XCTFail() } catch { }
        }
        do { try await api.applyEncryptionResetPlan(reset, connectionID: nil); XCTFail() } catch { }
        EncryptionManagementFixtureProtocol.maximumUserVersion = 1
        let oldAPI = try ChatAPIClient(session: NativeEncryptionManagementFixture.account.session, network: NativeEncryptionManagementFixture.network())
        try await oldAPI.discover()
        do { try await oldAPI.applyEncryptionResetPlan(reset, connectionID: "synthetic-live-id"); XCTFail() } catch ChatAPIError.unsupportedAPI { }
        XCTAssertTrue(EncryptionManagementFixtureProtocol.writes.isEmpty)
    }
    func testLostResetResponsePersistsOnlyFingerprintsAndReconcilesWithoutReplay() async throws {
        let f = try fixture(), before = snapshot(f.pair), directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = ChatEncryptionChangeCoordinator(journal: .init(directory: directory))
        coordinator.activate(scope: scope, ownerID: 10)
        var desired: ChatEncryptionKeyPair?, writes = 0
        do {
            _ = try await coordinator.perform(.reset(password: password, confirmation: password, review: review(before)), original: before, read: { before }, dispatch: { plan, connection in
                writes += 1; desired = plan.replacement
                XCTAssertEqual(connection, before.connectionID); XCTAssertEqual(coordinator.pending?.kind, .reset)
                throw URLError(.timedOut)
            }, check: {})
            XCTFail()
        } catch { }
        let pair = try XCTUnwrap(desired), bytes = try Data(contentsOf: directory.appendingPathComponent(scope + ".json")), stored = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        for secret in [password, f.publicKey, f.wrappedPrivateKey, pair.public_key, pair.private_key_enc] { XCTAssertFalse(stored.contains(secret)) }
        let restarted = ChatEncryptionChangeCoordinator(journal: .init(directory: directory)); restarted.activate(scope: scope, ownerID: 10)
        XCTAssertEqual(restarted.pending, coordinator.pending)
        try restarted.reconcile(before); XCTAssertNotNil(restarted.pending)
        do { _ = try await restarted.perform(.reset(password: password, confirmation: password, review: review(before)), original: before, read: { before }, dispatch: { _, _ in writes += 1 }, check: {}); XCTFail() } catch { }
        try restarted.reconcile(snapshot(pair, accountScope: String(repeating: "b", count: 64))); XCTAssertNotNil(restarted.pending)
        try restarted.reconcile(snapshot(pair)); XCTAssertNil(restarted.pending)
        XCTAssertEqual(writes, 1)
    }
    func testCoordinatorCannotUseReviewOrReadbackFromAnotherAccountScope() async throws {
        let f = try fixture(), other = snapshot(f.pair, accountScope: String(repeating: "b", count: 64))
        let coordinator = ChatEncryptionChangeCoordinator(journal: .init(directory: nil))
        coordinator.activate(scope: scope, ownerID: 10)
        var writes = 0
        do {
            _ = try await coordinator.perform(.reset(password: password, confirmation: password, review: review(other)), original: other,
                read: { other }, dispatch: { _, _ in writes += 1 }, check: {})
            XCTFail("Another account's review dispatched")
        } catch { }
        XCTAssertEqual(writes, 0); XCTAssertNil(coordinator.pending)
        let original = snapshot(f.pair)
        var desired: ChatEncryptionKeyPair?
        do {
            _ = try await coordinator.perform(.reset(password: password, confirmation: password, review: review(original)), original: original,
                read: { desired.map { self.snapshot($0, accountScope: String(repeating: "b", count: 64)) } ?? original },
                dispatch: { plan, _ in writes += 1; desired = plan.replacement }, check: {})
            XCTFail("Other account readback confirmed reset")
        } catch { }
        XCTAssertEqual(writes, 1); XCTAssertNotNil(coordinator.pending)
    }
}
