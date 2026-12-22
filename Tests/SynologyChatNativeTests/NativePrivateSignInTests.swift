import XCTest
import Darwin
@testable import SynologyChatNative

@MainActor final class NativePrivateSignInTests: XCTestCase {
    private let secret = #"Synthetic "$() café 😀"# + "\n "
    private var account: ChatAccount { .init(session: .init(baseURL: URL(string: "https://private-sign-in-fixture.invalid")!, sid: "synthetic", synoToken: "synthetic"), username: "synthetic-user", importedFromOfficialApp: false) }
    private func data(password: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["server": "https://private-sign-in-fixture.invalid:5001", "username": "synthetic-user", "password": password ?? secret])
    }
    private func credentials(password: String? = nil) throws -> NativePrivateSignInFile.Credentials { try NativePrivateSignInFile.decode(data(password: password)) }
    private func file() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("synthetic-sign-in.json")
        try data().write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }
    func testPrivateFileReadPreservesSecretAndDescriptionsAreRedacted() throws {
        let file = try file(), before = try Data(contentsOf: file), value = try NativePrivateSignInFile.load(file)
        XCTAssertEqual(value.identity.username, "synthetic-user")
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(String(describing: value), "[private local sign-in]")
        XCTAssertEqual(String(reflecting: value), "[private local sign-in]")
        XCTAssertFalse(String(reflecting: value).contains(secret))
        XCTAssertNotEqual(value.scopeFingerprint, try credentials(password: "changed").scopeFingerprint)
    }
    func testUnsafeFilesAndPermissiveParentsCannotBeRead() throws {
        let file = try file(), folder = file.deletingLastPathComponent()
        let link = folder.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try NativePrivateSignInFile.load(link))
        let hardLink = folder.appendingPathComponent("hard-link.json")
        try FileManager.default.linkItem(at: file, to: hardLink)
        XCTAssertThrowsError(try NativePrivateSignInFile.load(file))
        try FileManager.default.removeItem(at: hardLink)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        XCTAssertThrowsError(try NativePrivateSignInFile.load(file))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try NativePrivateSignInFile.load(file))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let fifo = folder.appendingPathComponent("pipe.json"); XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try NativePrivateSignInFile.load(fifo))
        XCTAssertThrowsError(try NativePrivateSignInFile.load(folder.appendingPathComponent("missing.json")))
    }
    func testInvalidInputHasNoRawSecretInErrors() throws {
        for object in [["server": "http://example.invalid", "username": "user", "password": secret],
                       ["server": "https://user:secret@example.invalid", "username": "user", "password": secret],
                       ["server": "https://example.invalid?secret=value", "username": "user", "password": secret],
                       ["server": "https://example.invalid", "username": "user", "password": ""],
                       ["server": "https://example.invalid", "username": "user", "password": secret, "command": "do not execute"]] {
            do { _ = try NativePrivateSignInFile.decode(JSONSerialization.data(withJSONObject: object)); XCTFail() }
            catch { XCTAssertEqual(error as? NativePrivateSignInFile.Failure, .invalid); XCTAssertFalse(String(describing: error).contains(secret)) }
        }
        XCTAssertThrowsError(try NativePrivateSignInFile.decode(Data(repeating: 0x20, count: 16 * 1024 + 1)))
    }
    func testCredentialOnlyEntersAuthenticatedPOSTAndNeverURL() async throws {
        let value = try credentials(), expectedSecret = secret
        var requests = 0
        PrivateSignInProtocol.handler = { request in
            requests += 1
            if requests == 1 { return #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"# }
            XCTAssertEqual(request.httpMethod, "POST"); XCTAssertFalse(request.url!.absoluteString.contains("passwd"))
            var payload = request.httpBody ?? Data()
            if payload.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; payload.append(contentsOf: buffer.prefix(n)) }
            }
            var parts = URLComponents(); parts.percentEncodedQuery = String(decoding: payload, as: UTF8.self)
            let fields = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(fields["passwd"], expectedSecret); XCTAssertEqual(fields["account"], "synthetic-user"); XCTAssertEqual(fields["otp_code"], "123456")
            return #"{"success":true,"data":{"sid":"synthetic-session","synotoken":"synthetic-token"}}"#
        }
        defer { PrivateSignInProtocol.handler = nil }
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [PrivateSignInProtocol.self]
        let result = try await value.signIn(otp: "123456", using: ChatAuthentication(network: URLSession(configuration: configuration)))
        XCTAssertEqual(result.username, "synthetic-user"); XCTAssertEqual(requests, 2)
    }
    func testCancelAndReplacementRejectLateFileReadAndDuplicateStart() async throws {
        let signIn = NativePrivateSignIn(), held = expectation(description: "Private read held")
        var release: CheckedContinuation<NativePrivateSignInFile.Credentials, Never>?, authCalls = 0, connections = 0
        let old = try XCTUnwrap(signIn.start(load: { await withCheckedContinuation { release = $0; held.fulfill() } }, authenticate: { _, _ in authCalls += 1; return .init(account: self.account) }, onSignIn: { _ in connections += 1 }))
        await fulfillment(of: [held], timeout: 1)
        XCTAssertNil(signIn.start(onSignIn: { _ in XCTFail() }))
        signIn.cancel()
        let new = try XCTUnwrap(signIn.start(load: { try self.credentials() }, authenticate: { _, _ in .init(account: self.account) }, onSignIn: { _ in connections += 1 }))
        release?.resume(returning: try credentials()); await old.value; await new.value
        XCTAssertEqual(authCalls, 0); XCTAssertEqual(connections, 1); XCTAssertFalse(signIn.working)
    }
    func testOTPIsBoundToUnchangedFileAndSuccessfulHandoffSurvivesDisappearance() async throws {
        let signIn = NativePrivateSignIn(); var calls = 0, connected = false
        let auth: (NativePrivateSignInFile.Credentials, String) async throws -> NativePrivateSignInSession.Result = { _, code in
            calls += 1
            if calls == 1 { XCTAssertEqual(code, ""); throw ChatSignInError.otpRequired }
            if calls == 2 { XCTAssertEqual(code, "bad"); throw ChatSignInError.otpInvalid }
            XCTAssertEqual(code, "123456"); return .init(account: self.account)
        }
        let first = try XCTUnwrap(signIn.start(otp: "unused", load: { try self.credentials() }, authenticate: auth, onSignIn: { _ in XCTFail() })); await first.value
        XCTAssertTrue(signIn.requiresOTP)
        let second = try XCTUnwrap(signIn.start(otp: "bad", load: { try self.credentials() }, authenticate: auth, onSignIn: { _ in XCTFail() })); await second.value
        XCTAssertEqual(signIn.failure, .otpInvalid)
        let third = try XCTUnwrap(signIn.start(otp: "123456", load: { try self.credentials() }, authenticate: auth, onSignIn: { _ in
            signIn.cancel(); await Task.yield(); XCTAssertFalse(Task.isCancelled); connected = true
        })); await third.value
        XCTAssertTrue(connected); XCTAssertFalse(signIn.requiresOTP)
    }
    func testPermissionDenialEndsVerificationChallenge() async throws {
        for denial: Error in [ChatAPIError.server(105), ChatAPIError.http(403), ChatSignInError.rejected(105)] {
            let signIn = NativePrivateSignIn()
            let first = try XCTUnwrap(signIn.start(load: { try self.credentials() }, authenticate: { _, _ in
                throw ChatSignInError.otpRequired
            }, onSignIn: { _ in XCTFail() }))
            await first.value
            XCTAssertTrue(signIn.requiresOTP)
            let second = try XCTUnwrap(signIn.start(otp: "123456", load: { try self.credentials() }, authenticate: { _, code in
                XCTAssertEqual(code, "123456")
                throw denial
            }, onSignIn: { _ in XCTFail() }))
            await second.value
            XCTAssertEqual(signIn.failure, .permission)
            XCTAssertFalse(signIn.requiresOTP)
        }
    }

    func testChangedPasswordCannotBorrowOTPAndErrorsNeverExposeUnderlyingDetails() async throws {
        let signIn = NativePrivateSignIn(); var calls = 0
        let first = try XCTUnwrap(signIn.start(load: { try self.credentials() }, authenticate: { _, _ in calls += 1; throw ChatSignInError.otpRequired }, onSignIn: { _ in XCTFail() })); await first.value
        let changed = try XCTUnwrap(signIn.start(otp: "123456", load: { try self.credentials(password: "different") }, authenticate: { _, _ in calls += 1; return .init(account: self.account) }, onSignIn: { _ in XCTFail() })); await changed.value
        XCTAssertEqual(calls, 1); XCTAssertEqual(signIn.failure, .changed); XCTAssertFalse(signIn.requiresOTP)
        let failed = try XCTUnwrap(signIn.start(load: { try self.credentials() }, authenticate: { _, _ in throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: self.secret]) }, onSignIn: { _ in XCTFail() })); await failed.value
        XCTAssertEqual(signIn.failure, .connection); XCTAssertFalse(try XCTUnwrap(signIn.failure).message.contains(secret))
    }
}
private final class PrivateSignInProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) -> String)?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "private-sign-in-fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        let data = Data(handler(request).utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
