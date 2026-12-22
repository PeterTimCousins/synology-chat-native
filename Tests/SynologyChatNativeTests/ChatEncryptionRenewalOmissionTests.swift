import XCTest
import Sodium
@testable import SynologyChatNative

/// Renewal leaves out only what the current key cannot open, and never without saying so.
@MainActor final class ChatEncryptionRenewalOmissionTests: XCTestCase {
    private struct Fixture: Decodable {
        let password, publicKey, wrappedPrivateKey, wrappedChannelKey, channelKey: String
        var pair: ChatEncryptionKeyPair { .init(public_key: publicKey, private_key_enc: wrappedPrivateKey) }
    }
    private typealias Envelope = ChatEncryptionManagement.Envelope
    private typealias Wire = EncryptionManagementFixtureProtocol
    private func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))))
    }
    /// Sealed for a key pair this account no longer has, as after a forgotten password.
    private func foreignEnvelope() throws -> String {
        let other = try ChatEncryptionManagement.generateKeyPair(password: "Another password", confirmation: "Another password")
        return try ChatContentCrypto.wrapChannelKey(Data(repeating: 9, count: 32), publicKey: ChatContentCrypto.decodeBase64(other.public_key))
    }
    private func model(_ f: Fixture, channels: [Envelope], archives: [Envelope]) async throws -> NativeChatPreviewModel {
        let model = try await NativeEncryptionManagementFixture.makeModel(pair: f.pair)
        Wire.renewalChannels = channels; Wire.renewalArchives = archives
        addTeardownBlock { @MainActor in model.signOutLocally() }; return model
    }
    private func plan(_ f: Fixture, channels: [Envelope], archives: [Envelope] = [], password: String? = nil) throws -> ChatEncryptionManagement.Plan {
        try ChatEncryptionManagement.renewalPlan(existing: f.pair, oldPassword: password ?? f.password, password: f.password, confirmation: f.password,
                                                 inventory: .init(channels: channels, archives: archives, isComplete: true))
    }
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }; return folder
    }
    private func backedUp(_ review: ChatEncryptionRenewalReview, _ model: NativeChatPreviewModel) async throws -> ChatEncryptionRenewalReview {
        let file = try folder().appendingPathComponent("private.key")
        let saved = try await model.saveEncryptionRenewalBackup(review, chooseDestination: { file })
        return try XCTUnwrap(saved)
    }

    func testAcceptedOmissionsAreNamedAndLeftUntouchedWhileEveryReadableKeyMoves() async throws {
        let f = try fixture(), foreign = try foreignEnvelope()
        let model = try await model(f, channels: [.init(id: 24, wrappedKey: f.wrappedChannelKey), .init(id: 26, wrappedKey: foreign), .init(id: 27, wrappedKey: "")],
                                    archives: [.init(id: 4, wrappedKey: f.wrappedChannelKey), .init(id: 5, wrappedKey: "damaged")])
        let review = try await backedUp(try await model.prepareEncryptionRenewal(password: f.password), model)
        XCTAssertEqual(review.channelCount, 1); XCTAssertEqual(review.archiveCount, 1)
        XCTAssertEqual(review.omissions, [.init(kind: .conversation, id: 26, name: "Synthetic encrypted"),
                                          .init(kind: .conversation, id: 27, name: "Synthetic encrypted"),
                                          .init(kind: .archive, id: 5, name: "Archive 5")])
        XCTAssertFalse(review.isReadyToRenew)
        do { _ = try await model.changeEncryption(.renew(review: review), original: review.snapshot); XCTFail("Renewed without acceptance") } catch { }
        XCTAssertTrue(Wire.writes.isEmpty); XCTAssertNil(model.encryptionChanges.pending)

        let accepted = review.acceptingOmissions(true)
        XCTAssertFalse(accepted.acceptingOmissions(false).isReadyToRenew)
        let after = try await model.changeEncryption(.renew(review: accepted), original: accepted.snapshot)
        XCTAssertNil(model.encryptionChanges.pending)
        let sent = try XCTUnwrap(Wire.writes.first)
        XCTAssertEqual(sent["channel_ids"], "[24]"); XCTAssertEqual(sent["archive_ids"], "[4]")
        XCTAssertEqual(Wire.renewalChannels[1].wrappedKey, foreign); XCTAssertEqual(Wire.renewalArchives[1].wrappedKey, "damaged")
        let secret = try ChatContentCrypto.unlockPrivateKey(after.owner.pair.private_key_enc, password: f.password)
        let publicKey = try ChatContentCrypto.decodeBase64(after.owner.pair.public_key)
        for moved in [Wire.renewalChannels[0], Wire.renewalArchives[0]] {
            XCTAssertEqual(try ChatContentCrypto.unwrapChannelKey(moved.wrappedKey, publicKey: publicKey, privateKey: secret), try ChatContentCrypto.decodeBase64(f.channelKey))
        }
    }

    func testNothingReadableAndAWrongPasswordStopDifferently() async throws {
        let f = try fixture(), foreign = try foreignEnvelope(), unreadable = [Envelope(id: 24, wrappedKey: foreign)]
        XCTAssertThrowsError(try plan(f, channels: unreadable, archives: [.init(id: 4, wrappedKey: "")])) {
            XCTAssertEqual($0 as? ChatEncryptionManagement.Failure, .nothingReadable)
        }
        XCTAssertThrowsError(try plan(f, channels: unreadable, password: "Incorrect synthetic password")) {
            guard case ChatCryptoError.authenticationFailed = $0 else { return XCTFail("A wrong password looked like unreadable entries: \($0)") }
        }
        let model = try await model(f, channels: unreadable, archives: [])
        do { _ = try await model.prepareEncryptionRenewal(password: f.password); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("Nothing was changed"), error.localizedDescription) }
        XCTAssertTrue(Wire.writes.isEmpty)
        XCTAssertNoThrow(try plan(f, channels: []), "An account without encrypted history can still renew")
    }

    func testAKeyThatOpensIsNeverLeftOut() throws {
        let f = try fixture(), good = Envelope(id: 1, wrappedKey: f.wrappedChannelKey)
        // The same key in every spelling another Base64 encoder might use.
        let bytes = try ChatContentCrypto.decodeBase64(f.wrappedChannelKey).base64EncodedString()
        let urlSafe = bytes.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let wrappedLines = String(bytes.prefix(76)) + "\r\n" + bytes.dropFirst(76) + "\r\n"
        let result = try plan(f, channels: [good, .init(id: 2, wrappedKey: urlSafe), .init(id: 3, wrappedKey: wrappedLines)])
        XCTAssertEqual(result.channels.map(\.id), [1, 2, 3]); XCTAssertTrue(result.omittedChannelIDs.isEmpty)
        // A box that opens but holds something else must stop, not disappear.
        let publicKey = try ChatContentCrypto.decodeBase64(f.publicKey)
        for contents in ["short", Data(repeating: 1, count: 31).base64EncodedString()] {
            let sealed = try XCTUnwrap(Sodium().box.seal(message: Array(contents.utf8), recipientPublicKey: Array(publicKey)))
            XCTAssertThrowsError(try plan(f, channels: [good, .init(id: 2, wrappedKey: Data(sealed).base64EncodedString())])) {
                XCTAssertEqual($0 as? ChatEncryptionManagement.Failure, .unsafeContentKey)
            }
        }
    }

    func testAReviewCannotHideAnOmissionOrOutliveAChange() async throws {
        let f = try fixture(), foreign = try foreignEnvelope()
        let model = try await model(f, channels: [.init(id: 24, wrappedKey: f.wrappedChannelKey), .init(id: 26, wrappedKey: foreign)], archives: [])
        let review = try await backedUp(try await model.prepareEncryptionRenewal(password: f.password), model).acceptingOmissions(true)
        let inventory = ChatEncryptionManagement.Inventory(channels: Wire.renewalChannels, archives: [], isComplete: true)
        XCTAssertThrowsError(try ChatEncryptionRenewalReview(snapshot: review.snapshot, inventory: inventory, plan: review.plan, accountLabel: "Synthetic"))
        // Someone shares the conversation again, so it can be opened now and must not be left out.
        Wire.renewalChannels[1] = .init(id: 26, wrappedKey: f.wrappedChannelKey)
        do { _ = try await model.changeEncryption(.renew(review: review), original: review.snapshot); XCTFail("Left out a readable conversation") } catch { }
        XCTAssertTrue(Wire.writes.isEmpty); XCTAssertNil(model.encryptionChanges.pending)
    }

    func testRestartedReceiptIgnoresOnlyWhatWasLeftOut() async throws {
        let f = try fixture(), foreign = try foreignEnvelope()
        let model = try await model(f, channels: [.init(id: 24, wrappedKey: f.wrappedChannelKey), .init(id: 26, wrappedKey: foreign)],
                                    archives: [.init(id: 4, wrappedKey: f.wrappedChannelKey), .init(id: 5, wrappedKey: "")])
        let review = try await backedUp(try await model.prepareEncryptionRenewal(password: f.password), model).acceptingOmissions(true)
        let scope = try XCTUnwrap(review.snapshot.accountScope), directory = try folder(), owner = review.snapshot.owner.userID
        let before = ChatEncryptionManagement.Inventory(channels: Wire.renewalChannels, archives: Wire.renewalArchives, isComplete: true)
        let first = ChatEncryptionChangeCoordinator(journal: .init(directory: directory)); first.activate(scope: scope, ownerID: owner)
        do {
            _ = try await first.perform(.renew(review: review), original: review.snapshot, read: { review.snapshot },
                dispatch: { _, _ in throw URLError(.timedOut) }, readRenewalInventory: { _ in before }, check: {})
            XCTFail()
        } catch { }
        let restarted = ChatEncryptionChangeCoordinator(journal: .init(directory: directory)); restarted.activate(scope: scope, ownerID: owner)
        XCTAssertEqual(restarted.pending?.omittedChannelIDs, [26]); XCTAssertEqual(restarted.pending?.omittedArchiveIDs, [5])
        let after = ChatEncryptionManagementSnapshot(owner: .init(userID: owner, pair: review.plan.replacement), accountGeneration: review.snapshot.accountGeneration,
                                                     connectionID: review.snapshot.connectionID, accountScope: scope)
        func reconcile(_ channels: [Envelope], _ archives: [Envelope], complete: Bool = true) throws -> Bool {
            try restarted.reconcile(after, inventory: .init(channels: channels, archives: archives, isComplete: complete))
            return restarted.pending == nil
        }
        let left = [Envelope(id: 26, wrappedKey: foreign)], leftArchive = [Envelope(id: 5, wrappedKey: "")]
        XCTAssertFalse(try reconcile(before.channels, before.archives), "The old keys are still there")
        XCTAssertFalse(try reconcile(left, review.plan.archives + leftArchive), "A moved conversation is missing")
        XCTAssertFalse(try reconcile([.init(id: 24, wrappedKey: "")] + left, review.plan.archives + leftArchive), "A moved key came back damaged")
        XCTAssertFalse(try reconcile(review.plan.channels + left + [.init(id: 30, wrappedKey: "")], review.plan.archives + leftArchive), "An unknown damaged entry")
        XCTAssertFalse(try reconcile(review.plan.channels + left, review.plan.archives + leftArchive, complete: false))
        XCTAssertTrue(try reconcile(review.plan.channels + left, review.plan.archives + leftArchive))
    }

    func testReceiptSavedBeforeOmissionsExistedStillLoads() throws {
        let f = try fixture(), record = try ChatEncryptionWriteRecord(ownerID: 10, plan: plan(f, channels: [.init(id: 24, wrappedKey: f.wrappedChannelKey)]))
        let text = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(text.contains("omitted"), "Nothing left out writes the same receipt as before")
        let loaded = try JSONDecoder().decode(ChatEncryptionWriteRecord.self, from: Data(text.utf8))
        try loaded.validate(); XCTAssertEqual(loaded, record)
    }

    func testReviewSheetWithOmissionsFits() async throws {
        let f = try fixture(), foreign = try foreignEnvelope()
        let model = try await model(f, channels: [.init(id: 24, wrappedKey: f.wrappedChannelKey), .init(id: 26, wrappedKey: foreign)], archives: [.init(id: 5, wrappedKey: "")])
        let review = try await model.prepareEncryptionRenewal(password: f.password)
        let image = try await renderEvidence(NativeEncryptionRenewalView(model: model, review: review), name: "renewal-omissions", width: 580, height: 660)
        XCTAssertGreaterThan(image.pixelsWide, 0)
        let many = (1...12).map { ChatEncryptionRenewalReview.Omission(kind: $0 < 9 ? .conversation : .archive, id: Int64($0), name: "Conversation with a rather long name number \($0)") }
        _ = try await renderEvidence(NativeRenewalOmissionsView(omissions: many, accepted: .constant(true)).frame(width: 528).padding().background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text),
                                     name: "renewal-omissions-many", width: 580, height: 340)
    }
}
