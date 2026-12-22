import XCTest
import Darwin
@testable import SynologyChatNative

@MainActor final class NativeEncryptionKeyFileTests: XCTestCase {
    private struct Fixture: Decodable {
        let privateKey, publicKey, wrappedPrivateKey, wrappedChannelKey, encryptedMessage, message: String
        var pair: ChatEncryptionKeyPair { .init(public_key: publicKey, private_key_enc: wrappedPrivateKey) }
    }
    private func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))))
    }
    private func file(_ data: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("private.key")
        try data.write(to: url); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }
    func testOfficialKeyEncodingAndBoundedInvalidInputs() throws {
        let f = try fixture(), key = try ChatContentCrypto.decodeBase64(f.privateKey)
        XCTAssertEqual(try NativeEncryptionKeyFile.decode(Data(f.privateKey.utf8)), key)
        XCTAssertEqual(try NativeEncryptionKeyFile.decode(Data([0xef, 0xbb, 0xbf]) + Data((" \n" + f.privateKey + "\r\n").utf8)), key)
        for bytes in [Data(), Data(repeating: 0x20, count: 201), Data([0xff]), Data("invalid key!".utf8), Data(Data(repeating: 1, count: 31).base64EncodedString().utf8)] {
            XCTAssertThrowsError(try NativeEncryptionKeyFile.decode(bytes))
        }
    }
    func testReadIsLocalBoundedReadOnlyAndRejectsLinksDirectoriesAndPipes() throws {
        let bytes = Data(try fixture().privateKey.utf8), url = try file(bytes)
        XCTAssertEqual(try NativeEncryptionKeyFile.load(url), try NativeEncryptionKeyFile.decode(bytes))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let link = url.deletingLastPathComponent().appendingPathComponent("link.key")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try NativeEncryptionKeyFile.load(link))
        XCTAssertThrowsError(try NativeEncryptionKeyFile.load(url.deletingLastPathComponent()))
        let fifo = url.deletingLastPathComponent().appendingPathComponent("pipe.key")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try NativeEncryptionKeyFile.load(fifo))
        XCTAssertThrowsError(try NativeEncryptionKeyFile.load(URL(string: "https://example.invalid/private.key")!))
        try Data(repeating: 0x20, count: 201).write(to: url)
        XCTAssertThrowsError(try NativeEncryptionKeyFile.load(url))
    }
    func testImportedKeyValidatesPairDecryptsHistoryAndRewrapsSameKey() throws {
        let f = try fixture(), session = ChatEncryptionSession(), key = try NativeEncryptionKeyFile.decode(Data(f.privateKey.utf8))
        try session.unlock(f.pair, privateKey: key)
        let channelKey = try ChatContentCrypto.unwrapChannelKey(f.wrappedChannelKey, publicKey: ChatContentCrypto.decodeBase64(f.publicKey), privateKey: key)
        XCTAssertEqual(try ChatContentCrypto.decryptMessage(f.encryptedMessage, key: channelKey), f.message)
        try session.validateChannelEnvelope(f.wrappedChannelKey)
        let plan = try session.rewrapUnlocked(f.pair, password: "New synthetic passphrase", confirmation: "New synthetic passphrase")
        XCTAssertEqual(plan.replacement.public_key, f.publicKey)
        XCTAssertEqual(try ChatContentCrypto.unlockPrivateKey(plan.replacement.private_key_enc, password: "New synthetic passphrase"), key)
        XCTAssertTrue(plan.channels.isEmpty); XCTAssertTrue(plan.archives.isEmpty)
        let other = try ChatEncryptionManagement.generateKeyPair(password: "Other synthetic password", confirmation: "Other synthetic password")
        XCTAssertThrowsError(try session.rewrapUnlocked(other, password: "New synthetic passphrase", confirmation: "New synthetic passphrase"))
        session.lock()
        XCTAssertThrowsError(try session.rewrapUnlocked(f.pair, password: "New synthetic passphrase", confirmation: "New synthetic passphrase"))
        XCTAssertThrowsError(try session.unlock(other, privateKey: key)); XCTAssertFalse(session.isUnlocked)
    }
    func testImportedFileUnlocksRealModelConsumersAndPreservesOrdinaryDraft() async throws {
        let f = try fixture(), model = try NativeEncryptedUIFixture.makeModel(), url = try file(Data(f.privateKey.utf8))
        await NativeEncryptedUIFixture.connect(model)
        defer { model.signOutLocally() }
        let ordinary = try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":22,"name":"Ordinary synthetic","type":"private","encrypted":false,"unread":0}"#.utf8))
        model.channels.append(ordinary); model.selection = 22
        model.draft = "Ordinary unsent text"
        try await model.unlockEncryption(keyFile: url, scope: model.encryptionUnlockScope())
        XCTAssertTrue(model.encryptionUnlocked); XCTAssertEqual(model.draft, "Ordinary unsent text")
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        XCTAssertEqual(model.messageText(try XCTUnwrap(model.posts.first)), f.message)
        model.lockEncryption(); XCTAssertFalse(model.encryptionUnlocked); XCTAssertTrue(model.posts.isEmpty)
    }
    func testLateFileReadCannotUnlockAfterLockSignOutOrCancellation() async throws {
        for transition in 0..<3 {
            let f = try fixture(), model = try NativeEncryptedUIFixture.makeModel()
            await NativeEncryptedUIFixture.connect(model)
            let scope = try model.encryptionUnlockScope(), gate = ReadGate()
            let started = expectation(description: "File read suspended")
            let task = Task { try await model.unlockEncryption(keyFile: URL(fileURLWithPath: "/synthetic/private.key"), scope: scope, read: { _ in
                await gate.read(started: started)
            }) }
            await fulfillment(of: [started], timeout: 2)
            switch transition { case 0: model.lockEncryption(); case 1: model.signOutLocally(); default: task.cancel() }
            await gate.release(try NativeEncryptionKeyFile.decode(Data(f.privateKey.utf8)))
            do { try await task.value; XCTFail("Retired import unlocked account") } catch { }
            XCTAssertFalse(model.encryptionUnlocked)
            model.signOutLocally()
        }
    }
    private actor ReadGate {
        var continuation: CheckedContinuation<Data, Never>?
        func read(started: XCTestExpectation) async -> Data {
            await withCheckedContinuation { continuation = $0; started.fulfill() }
        }
        func release(_ key: Data) { continuation?.resume(returning: key); continuation = nil }
    }
}
