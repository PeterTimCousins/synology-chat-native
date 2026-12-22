import XCTest
import Darwin
@testable import SynologyChatNative

@MainActor final class NativeEncryptionKeyExportTests: XCTestCase {
    private struct Fixture: Decodable {
        let privateKey, publicKey, wrappedPrivateKey, password: String
        var pair: ChatEncryptionKeyPair { .init(public_key: publicKey, private_key_enc: wrappedPrivateKey) }
        var contents: Data { Data(privateKey.utf8) }
    }
    private func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))))
    }
    private func destination() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("private.key")
    }
    func testCanonicalExportAndReplacementArePrivateAndReimportable() throws {
        let f = try fixture(), file = try destination()
        try NativeEncryptionKeyFile.save(f.contents, to: file)
        XCTAssertEqual(try Data(contentsOf: file), f.contents)
        XCTAssertEqual(try NativeEncryptionKeyFile.load(file), try ChatContentCrypto.decodeBase64(f.privateKey))
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        try NativeEncryptionKeyFile.save(f.contents, to: file)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["private.key"])
    }
    func testUnsafeDestinationsAndInvalidContentsDoNotChangeExistingFilesOrLeaveStaging() throws {
        let f = try fixture(), file = try destination(), folder = file.deletingLastPathComponent()
        let original = Data("Preserve this existing file".utf8)
        try original.write(to: file)
        let link = folder.appendingPathComponent("link.key")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let fifo = folder.appendingPathComponent("pipe.key")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let directoryLink = folder.appendingPathComponent("linked-folder")
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: folder)
        for target in [link, fifo, folder, directoryLink.appendingPathComponent("another.key"), URL(string: "https://example.invalid/private.key")!] {
            XCTAssertThrowsError(try NativeEncryptionKeyFile.save(f.contents, to: target))
        }
        XCTAssertThrowsError(try NativeEncryptionKeyFile.save(Data("invalid".utf8), to: file))
        XCTAssertThrowsError(try NativeEncryptionKeyFile.save(f.contents + Data([0x0a]), to: file), "Exports must be canonical official text")
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), Set(["private.key", "link.key", "pipe.key", "linked-folder"]))
    }
    func testSessionOnlyExportsMatchingUnlockedKey() throws {
        let f = try fixture(), session = ChatEncryptionSession()
        XCTAssertThrowsError(try session.keyFileContents(matching: f.pair))
        try session.unlock(f.pair, password: f.password)
        XCTAssertEqual(try session.keyFileContents(matching: f.pair), f.contents)
        let other = try ChatEncryptionManagement.generateKeyPair(password: "Other synthetic password", confirmation: "Other synthetic password")
        XCTAssertThrowsError(try session.keyFileContents(matching: other))
        session.lock(); XCTAssertThrowsError(try session.keyFileContents(matching: f.pair))
    }
    func testActualModelExportRoundTripsAfterLockAndDoesNotRequireNetworkWrite() async throws {
        let f = try fixture(), model = try NativeEncryptedUIFixture.makeModel(), file = try destination()
        await NativeEncryptedUIFixture.connect(model)
        defer { model.signOutLocally() }
        var chooserCalled = false
        do { _ = try await model.saveEncryptionKey(chooseDestination: { chooserCalled = true; return file }); XCTFail() } catch { }
        XCTAssertFalse(chooserCalled)
        try model.unlockEncryption(password: f.password)
        let cancelled = try await model.saveEncryptionKey(chooseDestination: { nil })
        XCTAssertFalse(cancelled); XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let saved = try await model.saveEncryptionKey(chooseDestination: { file })
        XCTAssertTrue(saved); XCTAssertFalse(model.encryptionKeyExport.busy); XCTAssertTrue(model.encryptionUnlocked)
        XCTAssertEqual(try Data(contentsOf: file), f.contents)
        model.lockEncryption()
        try await model.unlockEncryption(keyFile: file, scope: model.encryptionUnlockScope())
        XCTAssertTrue(model.encryptionUnlocked)
    }
    func testHeldSaveChooserCannotExportAfterLockSignOutOrTaskCancellation() async throws {
        for transition in 0..<3 {
            let f = try fixture(), model = try NativeEncryptedUIFixture.makeModel(), file = try destination(), chooser = Chooser()
            await NativeEncryptedUIFixture.connect(model); try model.unlockEncryption(password: f.password)
            let started = expectation(description: "Chooser held")
            let task = Task { try await model.saveEncryptionKey(chooseDestination: { await chooser.choose(started) }) }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertTrue(model.encryptionKeyExport.busy)
            switch transition { case 0: model.lockEncryption(); case 1: model.signOutLocally(); default: task.cancel() }
            chooser.finish(file)
            do { _ = try await task.value; XCTFail("Retired export wrote a key") } catch { }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)); XCTAssertFalse(model.encryptionKeyExport.busy)
            model.signOutLocally()
        }
    }
    func testDuplicateExportAndLateRetiredChooserCannotBorrowReplacementSession() async throws {
        let f = try fixture(), model = try NativeEncryptedUIFixture.makeModel(), oldFile = try destination(), newFile = try destination()
        await NativeEncryptedUIFixture.connect(model); try model.unlockEncryption(password: f.password)
        defer { model.signOutLocally() }
        let first = Chooser(), second = Chooser(), heldFirst = expectation(description: "First held"), heldSecond = expectation(description: "Replacement held")
        let old = Task { try await model.saveEncryptionKey(chooseDestination: { await first.choose(heldFirst) }) }
        await fulfillment(of: [heldFirst], timeout: 2)
        var duplicateChooserCalled = false
        do { _ = try await model.saveEncryptionKey(chooseDestination: { duplicateChooserCalled = true; return oldFile }); XCTFail() } catch { }
        XCTAssertFalse(duplicateChooserCalled)
        model.lockEncryption(); try model.unlockEncryption(password: f.password)
        let current = Task { try await model.saveEncryptionKey(chooseDestination: { await second.choose(heldSecond) }) }
        await fulfillment(of: [heldSecond], timeout: 2)
        first.finish(oldFile)
        do { _ = try await old.value; XCTFail() } catch { }
        XCTAssertTrue(model.encryptionKeyExport.busy); XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        second.finish(newFile)
        let saved = try await current.value
        XCTAssertTrue(saved); XCTAssertFalse(model.encryptionKeyExport.busy)
        XCTAssertEqual(try Data(contentsOf: newFile), f.contents)
    }
    private final class Chooser {
        var continuation: CheckedContinuation<URL?, Never>?
        func choose(_ started: XCTestExpectation) async -> URL? {
            await withCheckedContinuation { continuation = $0; started.fulfill() }
        }
        func finish(_ destination: URL?) { continuation?.resume(returning: destination); continuation = nil }
    }
}
