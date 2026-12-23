import SwiftUI
import XCTest
@testable import SynologyChatNative

final class ChatSignInParityTests: XCTestCase {
    private typealias Fields = [String: String]
    private let signedIn = #"{"success":true,"data":{"sid":"synthetic-sid","synotoken":"synthetic-token"}}"#
    private let info = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"#
    private let infoWithMail = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Core.OTP.Mail":{"path":"entry.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"}}}"#

    override func tearDown() { SignInParityStub.reset(); super.tearDown() }

    private func network(_ handler: @escaping (URLRequest, Fields) throws -> String) -> URLSession {
        SignInParityStub.reset()
        SignInParityStub.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SignInParityStub.self]
        return URLSession(configuration: config)
    }
    private func signIn(_ auth: ChatAuthentication, address: String = "nas.test:5001", username: String = "Person", otp: String = "",
                        guest: Bool = false, trust: Bool = false) async throws -> ChatAccount {
        try await auth.signIn(address: address, username: username, password: "synthetic-password", otp: otp, asGuest: guest, trustDevice: trust)
    }

    // MARK: Session token

    func testSessionWithoutTokenOmitsItEverywhereAndStillDecodes() async throws {
        for reply in [#"{"sid":"s"}"#, #"{"sid":"s","synotoken":""}"#, #"{"sid":"s","synotoken":"--------"}"#] {
            let auth = ChatAuthentication(network: network { [info] _, fields in
                fields["api"] == "SYNO.API.Info" ? info : "{\"success\":true,\"data\":\(reply)}"
            })
            let account = try await signIn(auth)
            let restored = try JSONDecoder().decode(ChatAccount.self, from: JSONEncoder().encode(account))
            XCTAssertEqual(restored.session.synoToken, "")
            let api = try ChatAPIClient(session: restored.session)
            let request = try api.makeRequest(api: "SYNO.Chat.User", method: "list", version: 2, path: "entry.cgi", parameters: [:], jsonParameters: true)
            XCTAssertEqual(request.url?.query, "_sid=s")
            let socket = try ChatLiveConnection.request(session: restored.session, version: "v")
            XCTAssertEqual(socket.url?.query, "EIO=3&transport=websocket&client=browser&version_ui=v")
        }
        let session = ChatSession(baseURL: URL(string: "https://nas.test")!, sid: "s", synoToken: "t")
        XCTAssertEqual(try ChatLiveConnection.request(session: session, version: "v").url?.query,
                       "EIO=3&transport=websocket&SynoToken=t&client=browser&version_ui=v")
        XCTAssertEqual(try ChatAPIClient(session: session).makeRequest(api: "A", method: "m", version: 1, path: "entry.cgi", parameters: [:], jsonParameters: true).url?.query,
                       "_sid=s&SynoToken=t")
    }

    func testASessionWithAPlusReachesTheServerUnchanged() throws {
        let session = ChatSession(baseURL: URL(string: "https://nas.test")!, sid: "a+b/c", synoToken: "x+y")
        let request = try ChatAPIClient(session: session).makeRequest(api: "A", method: "m", version: 1, path: "entry.cgi", parameters: [:], jsonParameters: true)
        let socket = try ChatLiveConnection.request(session: session, version: "v")
        for url in [request.url, socket.url] {
            let query = try XCTUnwrap(url?.query)
            XCTAssertFalse(query.contains("+"), "The server reads a plain plus as a space")
            XCTAssertTrue(query.contains("SynoToken=x%2By"))
        }
        // Adding fields later, as uploads do, keeps it that way.
        var upload = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        upload.serverQueryItems = (upload.queryItems ?? []) + [URLQueryItem(name: "api", value: "B")]
        XCTAssertEqual(upload.url?.query, "_sid=a%2Bb/c&SynoToken=x%2By&api=B")
    }

    // MARK: A session the server does not know

    private let infoWithCheck = #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7},"SYNO.Chat.Misc":{"path":"entry.cgi","minVersion":1,"maxVersion":1,"requestFormat":"JSON"}}}"#

    /// Each sign-in makes "sid-1", "sid-2" and so on. `known` answers whether the server knows that session at this check.
    private func checked(store: (any ChatDeviceTrustStore)? = nil, checkReply: String? = nil,
                         known: @escaping (_ sid: String, _ check: Int) -> Bool) -> (ChatAuthentication, () -> (logins: [Fields], checks: Int)) {
        var logins: [Fields] = [], checks = 0
        let auth = ChatAuthentication(network: network { [infoWithCheck] request, fields in
            switch fields["api"] {
            case "SYNO.API.Info": return infoWithCheck
            case "SYNO.API.Auth":
                logins.append(fields)
                return "{\"success\":true,\"data\":{\"sid\":\"sid-\(logins.count)\",\"synotoken\":\"t\",\"did\":\"device\"}}"
            default:
                checks += 1
                XCTAssertEqual(request.url?.lastPathComponent, "SYNO.Chat.Misc")
                let sid = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "_sid" }?.value ?? ""
                if let checkReply { return checkReply }
                return known(sid, checks) ? #"{"success":true,"data":{}}"# : #"{"success":false,"error":{"code":119}}"#
            }
        }, deviceTrust: store, sessionCheckDelays: [0, 0.01, 0.01])
        return (auth, { (logins, checks) })
    }

    func testANewSessionTheServerKnowsIsCheckedOnce() async throws {
        let (auth, seen) = checked { _, _ in true }
        let account = try await signIn(auth)
        XCTAssertEqual(account.session.sid, "sid-1")
        XCTAssertEqual(seen().logins.count, 1); XCTAssertEqual(seen().checks, 1)
    }

    func testANewSessionTheServerKnowsALittleLaterIsKept() async throws {
        let (auth, seen) = checked { _, check in check == 3 }
        let account = try await signIn(auth)
        XCTAssertEqual(account.session.sid, "sid-1")
        XCTAssertEqual(seen().logins.count, 1)
    }

    func testANewSessionTheServerNeverKnowsIsReplacedOnce() async throws {
        let (auth, seen) = checked { sid, _ in sid == "sid-2" }
        let account = try await signIn(auth)
        XCTAssertEqual(account.session.sid, "sid-2")
        XCTAssertEqual(seen().logins.count, 2)
        let (never, count) = checked { _, _ in false }
        do { _ = try await signIn(never); XCTFail("A refused session must not be returned") }
        catch ChatSignInError.rejected(119) {}
        XCTAssertEqual(count().logins.count, 2, "Repeated sign-ins could lock the account")
    }

    func testAVerificationCodeIsNotSentTwice() async throws {
        let (auth, seen) = checked { _, _ in false }
        do { _ = try await signIn(auth, otp: "123456"); XCTFail("A refused session must not be returned") }
        catch ChatSignInError.rejected(119) {}
        XCTAssertEqual(seen().logins.count, 1)
    }

    func testATrustedMacSignsInAgainWithoutTheCode() async throws {
        let store = MemoryTrust()
        let (auth, seen) = checked(store: store) { sid, _ in sid == "sid-2" }
        let account = try await signIn(auth, otp: "123456", trust: true)
        XCTAssertEqual(account.session.sid, "sid-2")
        let logins = seen().logins
        XCTAssertEqual(logins.count, 2)
        XCTAssertEqual(logins.map { $0["otp_code"] }, ["123456", nil])
        XCTAssertEqual(logins.last?["device_id"], "device")
        XCTAssertEqual(store.values.count, 1, "The new trust must stay saved")
    }

    func testOtherProblemsOfTheCheckDoNotStopASignIn() async throws {
        for reply in [#"{"success":false,"error":{"code":105}}"#, "not json"] {
            let (auth, seen) = checked(checkReply: reply) { _, _ in true }
            let account = try await signIn(auth)
            XCTAssertEqual(account.session.sid, "sid-1"); XCTAssertEqual(seen().checks, 1)
        }
    }

    // MARK: Errors

    func testAccountStateErrorsAreExplainedAndEndTheCodeStep() async throws {
        var code = 0
        let auth = ChatAuthentication(network: network { [info] _, fields in
            fields["api"] == "SYNO.API.Info" ? info : "{\"success\":false,\"error\":{\"code\":\(code)}}"
        })
        for value in [160, 401, 402, 405, 407, 408, 409, 410, 411] {
            code = value
            do { _ = try await signIn(auth); XCTFail("\(value)") }
            catch let error as ChatSignInError {
                XCTAssertTrue(error.endsVerification, "\(value)")
                XCTAssertNotEqual(error.errorDescription, ChatSignInError.credentials.errorDescription)
                XCTAssertFalse(try XCTUnwrap(error.errorDescription).contains("\(value)"))
                XCTAssertNil(auth.codeStep)
            }
        }
        code = 400
        do { _ = try await signIn(auth); XCTFail() } catch ChatSignInError.credentials { }
        code = 406
        do { _ = try await signIn(auth); XCTFail() } catch ChatSignInError.otpRequired { }
        XCTAssertNotNil(auth.codeStep, "An enforced code opens the code step")
        XCTAssertFalse(ChatSignInError.otpRequired.endsVerification)
        XCTAssertFalse(ChatSignInError.rejected(999).endsVerification)
    }

    func testServerWithoutChatIsNamedButAnOldChatIsNot() async throws {
        for (listed, expected) in [(#""SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}"#, "Synology Chat is not installed or not running on this server. Contact your administrator."),
                                   (#""SYNO.Chat.User":{"path":"entry.cgi","minVersion":1,"maxVersion":1}"#, "This server does not support the required Chat API version.")] {
            let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://nas.test")!, sid: "s", synoToken: "t"),
                                        network: network { _, _ in "{\"success\":true,\"data\":{\(listed)}}" })
            try await api.discover()
            do { _ = try await api.users(); XCTFail() } catch { XCTAssertEqual(error.localizedDescription, expected) }
        }
    }

    // MARK: Port discovery

    private enum Port { case dsm, web, refused, untrusted, silent }
    private func resolve(_ address: String, primary: Port, alternate: Port, grace: Duration = .seconds(5)) async throws -> URL {
        let network = network { [info] request, fields in
            XCTAssertEqual(request.url?.scheme, "https")
            XCTAssertEqual(fields, ["api": "SYNO.API.Info", "method": "query", "version": "1", "query": "SYNO.API.Auth"])
            switch request.url?.port == 5001 ? alternate : primary {
            case .dsm: return info
            case .web: return "<html>"
            case .refused: throw URLError(.cannotConnectToHost)
            case .untrusted: throw URLError(.serverCertificateUntrusted)
            case .silent: throw SignInParityStub.Silence()
            }
        }
        defer { network.invalidateAndCancel() }
        return try await ChatServerPortDiscovery.resolve(ChatAuthentication.serverURL(address), network: network, grace: grace)
    }

    func testUntypedPortFindsDSMOnEitherPortAndPrefers443() async throws {
        for (primary, alternate, expected) in [(Port.dsm, Port.dsm, "https://nas.test/proxy"), (.dsm, .refused, "https://nas.test/proxy"),
                                               (.refused, .dsm, "https://nas.test:5001/proxy"), (.web, .dsm, "https://nas.test:5001/proxy"),
                                               (.untrusted, .dsm, "https://nas.test:5001/proxy")] {
            let url = try await resolve("nas.test/proxy", primary: primary, alternate: alternate)
            XCTAssertEqual(url.absoluteString, expected)
        }
        let waited = try await resolve("nas.test", primary: .silent, alternate: .dsm, grace: .milliseconds(50))
        XCTAssertEqual(waited.absoluteString, "https://nas.test:5001")
    }

    func testUnansweredPortsReportTheReason() async throws {
        for (primary, alternate, found) in [(Port.refused, Port.refused, "connection"), (.web, .refused, "serverNotFound"), (.untrusted, .web, "connection")] {
            do { _ = try await resolve("nas.test", primary: primary, alternate: alternate); XCTFail() }
            catch let error as ChatSignInError { XCTAssertEqual("\(error)", found) }
        }
    }

    func testTypedPortIsNotProbedAndDiscoveredPortIsUsedForTheLoginAndSession() async throws {
        let auth = ChatAuthentication(network: network { [info, signedIn] request, fields in
            if request.url?.port != 5001 { throw URLError(.cannotConnectToHost) }
            return fields["api"] == "SYNO.API.Info" ? info : signedIn
        })
        let account = try await signIn(auth, address: "nas.test")
        XCTAssertEqual(account.session.baseURL.absoluteString, "https://nas.test:5001")
        XCTAssertTrue(SignInParityStub.requests.filter { $0.fields["passwd"] != nil }.allSatisfy { $0.port == 5001 })
        SignInParityStub.requests = []
        _ = try await signIn(auth, address: "https://nas.test:5001")
        XCTAssertEqual(SignInParityStub.requests.map { $0.fields["api"] }, ["SYNO.API.Info", "SYNO.API.Auth"])
    }

    func testBareNameFallsBackToALocalHostOnlyWhenItIsNotAQuickConnectID() async throws {
        let handler: (URLRequest, Fields) throws -> String = { [info, signedIn] request, fields in
            if ["global.quickconnect.to", "global.quickconnect.cn"].contains(request.url?.host) { return #"{"errno":4}"# }
            XCTAssertEqual(request.url?.host, "diskstation")
            if request.url?.port != 5001 { throw URLError(.cannotConnectToHost) }
            return fields["api"] == "SYNO.API.Info" ? info : signedIn
        }
        let account = try await signIn(ChatAuthentication(network: network(handler)), address: "diskstation")
        XCTAssertEqual(account.session.baseURL.absoluteString, "https://diskstation:5001")
        XCTAssertNil(account.connectionAddress, "Restoring must not ask QuickConnect for a local host")
        let session = network(handler)
        do { _ = try await ChatServerResolver(network: session).resolveServer("diskstation", expectedIdentity: "saved"); XCTFail() }
        catch ChatQuickConnectError.discovery { }
        XCTAssertEqual(SignInParityStub.requests.count, 2, "Both QuickConnect registers, and no local host")
        do { _ = try await ChatServerResolver(network: session).resolveServer("quickconnect.to/diskstation"); XCTFail() }
        catch ChatQuickConnectError.discovery { }
        XCTAssertEqual(SignInParityStub.requests.count, 3, "Only the register that the address names")
    }

    // MARK: Trusted device

    func testTrustIsRequestedOnceSentLaterAndEndedByAnUntickedCode() async throws {
        let store = MemoryTrust()
        var reply = ""
        let auth = ChatAuthentication(network: network { [info] _, fields in fields["api"] == "SYNO.API.Info" ? info : reply }, deviceTrust: store)
        func login() -> Fields { SignInParityStub.requests.last?.fields ?? [:] }

        reply = #"{"success":false,"error":{"code":403}}"#
        do { _ = try await signIn(auth, guest: true, trust: true); XCTFail() } catch ChatSignInError.otpRequired { }
        XCTAssertNil(login()["enable_device_token"]); XCTAssertNil(login()["device_id"])
        XCTAssertEqual(auth.codeStep?.wasTrusted, false)

        reply = #"{"success":true,"data":{"sid":"s","synotoken":"t","did":"device-one"}}"#
        _ = try await signIn(auth, otp: "123456", guest: true, trust: true)
        XCTAssertEqual(login()["enable_device_token"], "yes"); XCTAssertNil(login()["device_id"])
        let name = try XCTUnwrap(login()["device_name"])
        XCTAssertEqual(store.values, ["nas.test:5001|guest_person": .init(deviceID: "device-one", deviceName: name)])

        reply = signedIn
        _ = try await signIn(auth, username: "PERSON", guest: true)
        XCTAssertEqual(login()["device_id"], "device-one"); XCTAssertEqual(login()["device_name"], name)
        XCTAssertNil(login()["enable_device_token"]); XCTAssertNil(login()["otp_code"])
        _ = try await signIn(auth)
        XCTAssertNil(login()["device_id"], "Another account must not receive this trust")
        _ = try await signIn(auth, address: "nas.test:5002", guest: true)
        XCTAssertNil(login()["device_id"], "Another server must not receive this trust")

        reply = #"{"success":false,"error":{"code":403}}"#
        do { _ = try await signIn(auth, guest: true); XCTFail() } catch ChatSignInError.otpRequired { }
        XCTAssertEqual(auth.codeStep?.wasTrusted, true)
        reply = signedIn
        _ = try await signIn(auth, otp: "123456", guest: true)
        XCTAssertTrue(store.values.isEmpty)
    }

    func testTrustStorageFailureKeepsTheSignInAndAnIDIsNotStoredUnasked() async throws {
        let store = MemoryTrust()
        let auth = ChatAuthentication(network: network { [info] _, fields in
            fields["api"] == "SYNO.API.Info" ? info : #"{"success":true,"data":{"sid":"s","did":"device"}}"#
        }, deviceTrust: store)
        _ = try await signIn(auth, otp: "123456")
        XCTAssertTrue(store.values.isEmpty); XCTAssertNil(auth.deviceTrustWarning)
        store.fails = true
        let account = try await signIn(auth, otp: "123456", trust: true)
        XCTAssertEqual(account.session.sid, "s"); XCTAssertNotNil(auth.deviceTrustWarning)
        let plain = ChatAuthentication(network: network { [info, signedIn] _, fields in fields["api"] == "SYNO.API.Info" ? info : signedIn })
        _ = try await signIn(plain, otp: "123456", trust: true)
        XCTAssertNil(SignInParityStub.requests.last?.fields["enable_device_token"], "Without a store there is no trust")
    }

    func testTrustKeysAndDeviceNames() {
        let relay = ChatResolvedServer(baseURL: URL(string: "https://203.0.113.10:62443")!, quickConnectIdentity: "ABC", tlsServerName: "nas.test")
        XCTAssertEqual(ChatDeviceTrust.key(for: relay, username: "User"), "quickconnect:abc|user")
        let direct = ChatResolvedServer(baseURL: URL(string: "https://NAS.test/proxy/")!, quickConnectIdentity: nil)
        XCTAssertEqual(ChatDeviceTrust.key(for: direct, username: "User"), "nas.test:443/proxy|user")
        XCTAssertEqual(ChatDeviceTrust.makeDeviceName(machineID: "A"), ChatDeviceTrust.makeDeviceName(machineID: "A"))
        XCTAssertEqual(ChatDeviceTrust.makeDeviceName(machineID: "A").count, 64)
        XCTAssertNotEqual(ChatDeviceTrust.makeDeviceName(machineID: nil), ChatDeviceTrust.makeDeviceName(machineID: nil))
        XCTAssertNotEqual(ChatDeviceTrustKeychain.serviceName(for: nil), ChatAccountKeychain.serviceName(for: nil))
    }

    // MARK: Emergency code

    func testEmergencyCodeIsOfferedOnlyWhenListedAndSendsTheTypedUsername() async throws {
        var mail = #"{"success":true}"#, listing = info
        let auth = ChatAuthentication(network: network { _, fields in
            switch fields["api"] {
            case "SYNO.API.Info": return listing
            case "SYNO.API.Auth": return #"{"success":false,"error":{"code":403}}"#
            default: return mail
            }
        })
        do { _ = try await signIn(auth, guest: true); XCTFail() } catch ChatSignInError.otpRequired { }
        XCTAssertNil(auth.codeStep?.emergencyCode)
        listing = infoWithMail
        do { _ = try await signIn(auth, guest: true); XCTFail() } catch ChatSignInError.otpRequired { }
        let route = try XCTUnwrap(auth.codeStep?.emergencyCode)
        XCTAssertFalse(SignInParityStub.requests.contains { $0.fields["api"] == "SYNO.Core.OTP.Mail" }, "Nothing is sent before the click")
        try await auth.sendEmergencyCode(route)
        XCTAssertEqual(SignInParityStub.requests.last?.fields, ["api": "SYNO.Core.OTP.Mail", "method": "send", "version": "1", "username": "\"Person\""])
        XCTAssertEqual(SignInParityStub.requests.last?.path, "/webapi/entry.cgi/SYNO.Core.OTP.Mail")
        mail = #"{"success":false,"error":{"code":400}}"#
        do { try await auth.sendEmergencyCode(route); XCTFail() } catch ChatEmergencyCodeError.rejected { }
        mail = "<html>"
        do { try await auth.sendEmergencyCode(route); XCTFail() } catch ChatEmergencyCodeError.unconfirmed { }
        XCTAssertEqual(SignInParityStub.requests.filter { $0.fields["api"] == "SYNO.Core.OTP.Mail" }.count, 3, "A lost reply is never retried")
    }

    // MARK: Remembered form

    func testKeepMeSignedInStartsOnAndRemembersTheLastChoice() throws {
        let name = "keep-signed-in-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(NativeSignInForm.keepsSignedIn(nil))
        // A form saved by an earlier version has no choice yet.
        defaults.set(Data(#"{"address":"https://nas.test","username":"person","asGuest":false}"#.utf8), forKey: NativeSignInForm.defaultsKey)
        XCTAssertEqual(NativeSignInForm.load(from: defaults)?.username, "person")
        XCTAssertTrue(NativeSignInForm.keepsSignedIn(NativeSignInForm.load(from: defaults)))
        for choice in [false, true] {
            NativeSignInForm(address: "https://nas.test", username: "person", keepsSignedIn: choice).save(to: defaults)
            XCTAssertEqual(NativeSignInForm.keepsSignedIn(NativeSignInForm.load(from: defaults)), choice)
        }
    }

    func testFormIsRememberedWithoutLinkParameters() throws {
        let suite = temporaryPreferences("synthetic.sign-in-form.")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(NativeSignInForm.load(from: defaults))
        NativeSignInForm(address: " https://nas.test:5001/?SynoToken=secret#x ", username: "person", asGuest: true).save(to: defaults)
        XCTAssertEqual(NativeSignInForm.load(from: defaults), .init(address: "https://nas.test:5001/", username: "person", asGuest: true))
        XCTAssertNil(defaults.string(forKey: Defaults.chatURL))
    }

    @MainActor func testCodeStepRendersEveryControl() async throws {
        let route = ChatEmergencyCodeRoute(server: .init(baseURL: URL(string: "https://nas.test")!, quickConnectIdentity: nil),
                                           endpoint: .init(path: "entry.cgi", minVersion: 1, maxVersion: 1, requestFormat: nil), username: "person")
        func height(_ route: ChatEmergencyCodeRoute?) -> CGFloat {
            NSHostingView(rootView: NativeSignInCodeFields(otp: .constant(""), trustDevice: .constant(true), emergencyCode: route,
                                                           authentication: ChatAuthentication()).frame(width: 384)).fittingSize.height
        }
        XCTAssertGreaterThan(height(route), height(nil), "The email link needs a server that offers it")
        _ = try await renderEvidence(NativeSignInCodeFields(otp: .constant("123456"), trustDevice: .constant(true), emergencyCode: route,
            authentication: ChatAuthentication()).frame(width: 384).padding(28), name: "sign-in-code-step", width: 440, height: 200)
    }

    func testPrivateSignInAcceptsADiscoveredPortButNoOther() async throws {
        func accepts(_ typed: String, _ actual: String) async throws -> Bool {
            let credentials = try NativePrivateSignInFile.decode(JSONSerialization.data(withJSONObject: ["server": typed, "username": "u", "password": "p"]))
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            do {
                _ = try await NativePrivateSignInSession.signIn(credentials, otp: "", file: folder.appendingPathComponent("session.json"), authenticate: { _, _ in
                    .init(session: .init(baseURL: URL(string: actual)!, sid: "s", synoToken: ""), username: "u", importedFromOfficialApp: false)
                })
                return true
            } catch ChatSignInError.response { return false }
        }
        for (typed, actual, expected) in [("https://nas.test", "https://nas.test:5001", true), ("https://nas.test", "https://nas.test", true),
                                          ("https://nas.test", "https://nas.test:8443", false), ("https://nas.test:443", "https://nas.test:5001", false)] {
            let accepted = try await accepts(typed, actual)
            XCTAssertEqual(accepted, expected, typed + " " + actual)
        }
    }
}

private final class MemoryTrust: ChatDeviceTrustStore, @unchecked Sendable {
    var values: [String: ChatDeviceTrust] = [:]
    var fails = false
    private func check() throws { if fails { throw ChatSignInError.storage } }
    func load(_ key: String) async throws -> ChatDeviceTrust? { try check(); return values[key] }
    func save(_ trust: ChatDeviceTrust, for key: String) async throws { try check(); values[key] = trust }
    func remove(_ key: String) async throws { try check(); values[key] = nil }
    func removeAll() async throws { try check(); values = [:] }
}

private final class SignInParityStub: URLProtocol {
    struct Silence: Error { }
    struct Sent { let port: Int?; let path: String; let fields: [String: String] }
    private static let lock = NSRecursiveLock()
    static var handler: ((URLRequest, [String: String]) throws -> String)?
    static var requests: [Sent] = []
    static func reset() { lock.lock(); defer { lock.unlock() }; handler = nil; requests = [] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        var form = URLComponents()
        // QuickConnect requests are JSON.
        if request.value(forHTTPHeaderField: "Content-Type") != "application/json" { form.percentEncodedQuery = String(decoding: bytes, as: UTF8.self) }
        let fields = Dictionary((form.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.requests.append(.init(port: request.url?.port, path: request.url?.path ?? "", fields: fields))
        do {
            guard let handler = Self.handler else { throw URLError(.unknown) }
            let body = try handler(request, fields)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch is Silence { }
        catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}
