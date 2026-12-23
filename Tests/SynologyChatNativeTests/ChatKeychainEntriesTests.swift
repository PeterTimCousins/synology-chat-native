import Security
import XCTest
@testable import SynologyChatNative

/// A stand-in for the macOS Keychain, with the rules measured for unsigned apps: only the build that made an
/// entry can read or delete it, and another build that writes to it leaves an entry nobody can read.
private final class SyntheticKeychain {
    struct Entry { var data: Data; var owner: String; var readable = true }
    var entries: [String: Entry] = [:]
    var failure: OSStatus?

    func keychain(for build: String) -> ChatKeychainEntries {
        .init(service: "synthetic", build: build, access: .init(read: { [self] _, name in
            if let failure { return (failure, nil) }
            guard let entry = entries[name] else { return (errSecItemNotFound, nil) }
            return entry.owner == build && entry.readable ? (errSecSuccess, entry.data) : (errSecAuthFailed, nil)
        }, write: { [self] _, name, data in
            if let failure { return failure }
            if let entry = entries[name], entry.owner != build { entries[name]?.data = data; entries[name]?.readable = false; return errSecSuccess }
            entries[name] = .init(data: data, owner: build)
            return errSecSuccess
        }, delete: { [self] _, name in
            if let failure { return failure }
            guard let entry = entries[name] else { return errSecItemNotFound }
            guard entry.owner == build else { return errSecInvalidOwnerEdit }
            entries[name] = nil
            return errSecSuccess
        }, names: { [self] _ in
            if let failure { return (failure, []) }
            return entries.isEmpty ? (errSecItemNotFound, []) : (errSecSuccess, entries.keys.sorted())
        }))
    }
}

final class ChatKeychainEntriesTests: XCTestCase {
    private let first = Data("first".utf8), second = Data("second".utf8)

    func testOneBuildSavesReplacesAndRemovesItsEntry() throws {
        let store = SyntheticKeychain(), app = store.keychain(for: "one")
        XCTAssertNil(try app.load("current"))
        try app.save(first, as: "current")
        try app.save(second, as: "current")
        XCTAssertEqual(try app.load("current"), second)
        XCTAssertEqual(Array(store.entries.keys), ["current"], "A signed app must keep a single entry")
        try app.remove("current")
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertNoThrow(try app.remove("current"))
    }

    func testANewBuildLeavesTheOlderEntryAloneAndKeepsItsOwn() throws {
        let store = SyntheticKeychain(), old = store.keychain(for: "one"), new = store.keychain(for: "two")
        try old.save(first, as: "current")
        XCTAssertNil(try new.load("current"), "An entry of another build counts as missing, without an error")
        try new.save(second, as: "current")
        XCTAssertEqual(try new.load("current"), second)
        XCTAssertEqual(try old.load("current"), first, "The older build must still be able to use its session")
        try new.remove("current")
        XCTAssertNil(try new.load("current"))
        XCTAssertEqual(try old.load("current"), first)
    }

    func testRemovingEverythingSkipsEntriesOfAnotherBuild() throws {
        let store = SyntheticKeychain(), old = store.keychain(for: "one"), new = store.keychain(for: "two")
        try old.save(first, as: "a")
        try new.save(second, as: "a")
        try new.save(second, as: "b")
        try new.removeAll()
        XCTAssertNil(try new.load("a")); XCTAssertNil(try new.load("b"))
        XCTAssertEqual(try old.load("a"), first)
    }

    func testARealKeychainFailureIsReported() throws {
        let store = SyntheticKeychain(), app = store.keychain(for: "one")
        try app.save(first, as: "current")
        store.failure = errSecNotAvailable
        XCTAssertThrowsError(try app.load("current"))
        XCTAssertThrowsError(try app.save(second, as: "current"))
        XCTAssertThrowsError(try app.remove("current"))
        XCTAssertThrowsError(try app.removeAll())
        store.failure = nil
        XCTAssertEqual(try app.load("current"), first)
    }

    func testAnEntryThatCannotBeReadBackDoesNotCountAsSaved() {
        var app = ChatKeychainEntries(service: "synthetic", build: "one")
        app.access = .init(read: { _, _ in (errSecItemNotFound, nil) }, write: { _, _, _ in errSecSuccess },
                           delete: { _, _ in errSecItemNotFound }, names: { _ in (errSecItemNotFound, []) })
        XCTAssertThrowsError(try app.save(first, as: "current"))
    }

    func testTheRunningAppHasACodeHash() {
        XCTAssertGreaterThanOrEqual(ChatKeychainEntries.currentBuild.count, 40)
    }
}
