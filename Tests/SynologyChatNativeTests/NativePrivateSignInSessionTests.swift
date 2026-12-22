import XCTest
@testable import SynologyChatNative

@MainActor final class NativePrivateSignInSessionTests: XCTestCase {
    private func credentials(password: String = "synthetic-private-password") throws -> NativePrivateSignInFile.Credentials {
        try NativePrivateSignInFile.decode(JSONSerialization.data(withJSONObject: ["server": "https://session-fixture.invalid", "username": "synthetic-user", "password": password]))
    }
    private func account(sid: String = "synthetic-session") -> ChatAccount {
        .init(session: .init(baseURL: URL(string: "https://session-fixture.invalid")!, sid: sid, synoToken: "synthetic-token"), username: "synthetic-user", importedFromOfficialApp: false)
    }
    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("private-session.json")
    }
    private func seed(_ file: URL) async throws {
        _ = try await NativePrivateSignInSession.signIn(credentials(), otp: "123456", file: file, validate: { _ in XCTFail() }, authenticate: { _, code in
            XCTAssertEqual(code, "123456"); return self.account()
        })
    }
    func testFirstLoginCachesOnlySessionAndSubsequentLaunchValidatesWithoutPasswordAuthentication() async throws {
        let file = try location(); var authentications = 0, validations = 0
        let first = try await NativePrivateSignInSession.signIn(credentials(), otp: "123456", file: file, validate: { _ in XCTFail() }, authenticate: { _, _ in authentications += 1; return self.account() })
        XCTAssertFalse(first.reused); XCTAssertNil(first.warning)
        let stored = try XCTUnwrap(String(data: NativePrivateSignInFile.loadData(file), encoding: .utf8))
        XCTAssertFalse(stored.contains("synthetic-private-password"))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let next = try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { cached in validations += 1; XCTAssertEqual(cached.session.sid, "synthetic-session") }, authenticate: { _, _ in authentications += 1; XCTFail("Session reuse must not submit the password"); return self.account() })
        XCTAssertTrue(next.reused); XCTAssertEqual(validations, 1); XCTAssertEqual(authentications, 1)
    }
    func testExpiredSessionRequestsFreshAuthenticationAndAcceptsCodeOnce() async throws {
        let file = try location(); try await seed(file); var calls = 0
        do {
            _ = try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { _ in throw ChatAPIError.server(106) }, authenticate: { _, code in calls += 1; XCTAssertEqual(code, ""); throw ChatSignInError.otpRequired })
            XCTFail()
        } catch ChatSignInError.otpRequired { }
        let result = try await NativePrivateSignInSession.signIn(credentials(), otp: "654321", file: file, validate: { _ in XCTFail("Code submission goes directly to Auth") }, authenticate: { _, code in calls += 1; XCTAssertEqual(code, "654321"); return self.account(sid: "replacement-session") })
        XCTAssertFalse(result.reused); XCTAssertEqual(result.account.session.sid, "replacement-session"); XCTAssertEqual(calls, 2)
    }
    func testNetworkFailureDoesNotTurnSessionReuseIntoRepeatedPasswordOrOTPAttempts() async throws {
        let file = try location(); try await seed(file); var calls = 0
        do {
            _ = try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { _ in throw ChatAPIError.connection }, authenticate: { _, _ in calls += 1; return self.account() })
            XCTFail()
        } catch ChatAPIError.connection { }
        XCTAssertEqual(calls, 0)
    }
    func testPermissionDenialPreservesCachedSessionWithoutAuthenticating() async throws {
        let file = try location()
        try await seed(file)
        let before = try Data(contentsOf: file)
        do {
            _ = try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { _ in
                throw ChatAPIError.server(105)
            }, authenticate: { _, _ in
                XCTFail("A denied operation must not submit the password")
                return self.account(sid: "unnecessary-replacement")
            })
            XCTFail("Expected a permission error")
        } catch ChatAPIError.server(105) { }
        XCTAssertEqual(try Data(contentsOf: file), before)
        let result = try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { _ in }, authenticate: { _, _ in
            XCTFail("Retry should validate the existing session")
            return self.account()
        })
        XCTAssertTrue(result.reused)
        XCTAssertEqual(result.account.session.sid, "synthetic-session")
    }

    func testDismissedValidationCannotStartPasswordLoginOnLateExpiry() async throws {
        let file = try location()
        try await seed(file)
        let held = expectation(description: "Validating cached session")
        var release: CheckedContinuation<Void, Never>?
        let task = Task {
            try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { _ in
                await withCheckedContinuation { release = $0; held.fulfill() }
                throw ChatAPIError.server(106)
            }, authenticate: { _, _ in
                XCTFail("A dismissed sign-in must not submit the password")
                return self.account()
            })
        }
        await fulfillment(of: [held], timeout: 1)
        task.cancel()
        release?.resume()
        do { _ = try await task.value; XCTFail() } catch is CancellationError { }
    }

    func testChangedCredentialFileCannotReuseOldSessionOrBorrowAnotherAccount() async throws {
        let file = try location(); try await seed(file); var calls = 0
        let fresh = try await NativePrivateSignInSession.signIn(credentials(password: "changed-secret"), otp: "", file: file, validate: { _ in XCTFail("Old context must not be validated") }, authenticate: { _, _ in calls += 1; return self.account(sid: "fresh-session") })
        XCTAssertFalse(fresh.reused); XCTAssertEqual(calls, 1)
        do {
            _ = try await NativePrivateSignInSession.signIn(credentials(password: "another-secret"), otp: "", file: file, validate: { _ in XCTFail() }, authenticate: { _, _ in
                .init(session: .init(baseURL: URL(string: "https://other-server.invalid")!, sid: "synthetic", synoToken: "synthetic"), username: "another-user", importedFromOfficialApp: false)
            })
            XCTFail("Another account/server must never be cached")
        } catch ChatSignInError.response { }
    }
    func testSessionStoragePathComesOnlyFromTheSignInRoute() async throws {
        let file = try location()
        try await seed(file)
        let cached = try NativePrivateSignInFile.loadData(file)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: cached) as? [String: Any])
        var saved = try XCTUnwrap(envelope["account"] as? [String: Any])
        XCTAssertNil(saved["sessionStorage"])
        saved["sessionStorage"] = ["privateFile": "file:///invented-location"]
        let bytes = try JSONSerialization.data(withJSONObject: saved)
        let decoded = try JSONDecoder().decode(ChatAccount.self, from: bytes)
        XCTAssertEqual(decoded.sessionStorage, .keychain)
        let reused = try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { _ in }, authenticate: { _, _ in
            XCTFail("Should reuse the synthetic account"); return decoded
        })
        XCTAssertEqual(reused.account.sessionStorage, .privateFile(file))
    }

    func testPrivateCleanupPreservesUnsafeAndMismatchedFiles() async throws {
        let file = try location()
        try await seed(file)
        let before = try Data(contentsOf: file)
        let session = account().session
        let wrongToken = ChatSession(baseURL: session.baseURL, sid: session.sid, synoToken: "different")
        let wrongServer = ChatSession(baseURL: URL(string: "https://different.invalid")!, sid: session.sid, synoToken: session.synoToken)
        for other in [ChatAccount(session: session, username: "other-user", importedFromOfficialApp: false),
                      ChatAccount(session: wrongToken, username: account().username, importedFromOfficialApp: false),
                      ChatAccount(session: wrongServer, username: account().username, importedFromOfficialApp: false)] {
            try await NativePrivateSignInSession.remove(ifMatching: other, from: file)
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
        let link = file.deletingLastPathComponent().appendingPathComponent("linked-session.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        do {
            try await NativePrivateSignInSession.remove(ifMatching: account(), from: link)
            XCTFail("A symlink must never select a session for removal")
        } catch NativePrivateSignInFile.Failure.unsafe { }
        XCTAssertEqual(try Data(contentsOf: file), before)
        try await NativePrivateSignInSession.remove(ifMatching: account(), from: file)
        try await NativePrivateSignInSession.remove(ifMatching: account(), from: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCacheReplacementDuringConditionalRemovalSurvives() async throws {
        let file = try location()
        let old = Data("old".utf8), new = Data("new".utf8)
        try NativePrivateSignInFile.saveData(old, to: file)
        let inspecting = expectation(description: "Removal inspecting the old record")
        let replacementStarted = expectation(description: "Another writer started")
        let resume = DispatchSemaphore(value: 0)
        let deletion = Task.detached {
            try NativePrivateSignInFile.removeData(from: file) { data in
                inspecting.fulfill()
                guard resume.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
                return data == old
            }
        }
        await fulfillment(of: [inspecting], timeout: 2)
        let writer = Task.detached {
            replacementStarted.fulfill()
            try NativePrivateSignInFile.saveData(new, to: file)
        }
        await fulfillment(of: [replacementStarted], timeout: 2)
        resume.signal()
        try await deletion.value
        try await writer.value
        XCTAssertEqual(try Data(contentsOf: file), new)
    }

    func testUnsafeCacheCannotBeUsedAndLocalSaveFailureKeepsSuccessfulLogin() async throws {
        let file = try location(); try await seed(file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        do {
            _ = try await NativePrivateSignInSession.signIn(credentials(), otp: "", file: file, validate: { _ in XCTFail() }, authenticate: { _, _ in XCTFail(); return self.account() }); XCTFail()
        } catch NativePrivateSignInFile.Failure.unsafe { }
        let unavailable = file.deletingLastPathComponent().appendingPathComponent("missing-folder/cache.json")
        let result = try await NativePrivateSignInSession.signIn(credentials(), otp: "123456", file: unavailable, validate: { _ in XCTFail() }, authenticate: { _, _ in self.account() })
        XCTAssertEqual(result.account.username, "synthetic-user"); XCTAssertNotNil(result.warning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unavailable.path))
    }
    func testCancelledAuthenticationCannotWriteSessionAfterLateResponse() async throws {
        let file = try location(), held = expectation(description: "Authentication held")
        var release: CheckedContinuation<ChatAccount, Never>?
        let run = Task { try await NativePrivateSignInSession.signIn(credentials(), otp: "123456", file: file, validate: { _ in XCTFail() }, authenticate: { _, _ in
            await withCheckedContinuation { release = $0; held.fulfill() }
        }) }
        await fulfillment(of: [held], timeout: 1); run.cancel(); release?.resume(returning: account())
        do { _ = try await run.value; XCTFail() } catch is CancellationError { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
