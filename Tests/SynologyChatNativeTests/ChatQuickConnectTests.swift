import XCTest
@testable import SynologyChatNative

final class ChatQuickConnectTests: XCTestCase {
    private let identity = "900150983cd24fb0d6963f7d28e17f72" // Synology legacy MD5 checksum for synthetic server ID "abc".
    private let discovery = #"{"errno":0,"server":{"serverID":"abc","ddns":"nas.example.test"},"service":{"port":443,"ext_port":443}}"#
    private func network(_ handler: @escaping (URLRequest) throws -> String) -> URLSession {
        QuickConnectStub.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.protocolClasses = [QuickConnectStub.self]
        return URLSession(configuration: config)
    }
    override func tearDown() { QuickConnectStub.handler = nil; super.tearDown() }

    func testIDsAndPublicURLsResolveWithoutUsingTheirHTTPTransport() throws {
        for address in ["ExampleID", "https://QuickConnect.to/ExampleID", "http://QuickConnect.to/ExampleID/", " quickconnect.to/ExampleID "] {
            let parsed = try XCTUnwrap(ChatQuickConnectAddress.parse(address))
            XCTAssertEqual(parsed.id, "ExampleID")
            XCTAssertEqual(parsed.discoveryHost, "global.quickconnect.to")
        }
        XCTAssertEqual(try ChatQuickConnectAddress.parse("https://exampleid.quickconnect.cn")?.discoveryHost, "global.quickconnect.cn")
        XCTAssertNil(try ChatQuickConnectAddress.parse("https://nas.example.test:5001"))
        XCTAssertNil(try ChatQuickConnectAddress.parse("localhost"))
        for address in ["ftp://quickconnect.to/ExampleID", "https://user:pass@quickconnect.to/ExampleID", "https://quickconnect.to:443/ExampleID",
                        "https://quickconnect.to/ExampleID/extra", "https://a.exampleid.us.quickconnect.to", "https://exampleid.1-2.quickconnect.to", "https://quickconnect.to/"] {
            XCTAssertThrowsError(try ChatQuickConnectAddress.parse(address))
        }
    }

    func testAddressesWithARegionNameTheirID() throws {
        for (address, host) in [("exampleid.us.quickconnect.to", "global.quickconnect.to"), ("https://ExampleID.de4.quickconnect.to/", "global.quickconnect.to"),
                                ("exampleid.sh.quickconnect.cn", "global.quickconnect.cn")] {
            let parsed = try XCTUnwrap(ChatQuickConnectAddress.parse(address), address)
            XCTAssertEqual(parsed.id, "exampleid"); XCTAssertEqual(parsed.discoveryHost, host); XCTAssertNotEqual(parsed.otherDiscoveryHost, host)
        }
    }

    func testABareIDUnknownToTheFirstRegisterIsFoundInTheOther() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery, identity] request in
            let body = requests.record(request)
            XCTAssertEqual(request.url?.scheme, "https"); XCTAssertFalse(body.contains("passwd"))
            switch request.url?.host {
            case "global.quickconnect.to": return #"{"errno":4,"sites":["us.quickconnect.to"]}"#
            case "us.quickconnect.to": return #"{"errno":4}"#
            case "global.quickconnect.cn": return discovery
            default: return "{\"success\":true,\"ezid\":\"\(identity)\"}"
            }
        }
        defer { network.invalidateAndCancel() }
        let found = try await ChatServerResolver(network: network).resolveServer("ExampleID")
        XCTAssertEqual(found.baseURL.host, "nas.example.test"); XCTAssertEqual(found.quickConnectIdentity, identity)
        XCTAssertEqual(requests.hosts, ["global.quickconnect.to", "us.quickconnect.to", "global.quickconnect.cn", "nas.example.test"])
    }

    /// The same ID can name someone else's NAS in the other register, and a first sign-in cannot tell them apart.
    func testAFirstSignInNeverReachesANASThatTheIntendedRegisterDidNotRuleOut() async throws {
        let unknown = #"{"errno":4}"#
        // What the first register answers: an error, or a reply. The last two do not rule out that it knows the ID.
        let cases: [(address: String, reply: String?)] = [
            ("https://ExampleID.quickconnect.to", nil), ("https://ExampleID.quickconnect.to", unknown), ("quickconnect.to/ExampleID", unknown),
            ("https://ExampleID.quickconnect.cn", nil), ("https://ExampleID.quickconnect.cn", unknown),
            ("ExampleID", nil), ("ExampleID", #"{"errno":9}"#), ("ExampleID", #"{"errno":4,"sites":["us.quickconnect.to"]}"#)]
        for (address, reply) in cases {
            let requests = QuickConnectRequests(), intended = address.hasSuffix(".cn") ? "global.quickconnect.cn" : "global.quickconnect.to"
            let network = network { [discovery, identity] request in
                let body = requests.record(request)
                XCTAssertFalse(body.contains("synthetic-password"), "\(address): the password was sent to \(request.url?.host ?? "")")
                switch request.url?.host {
                case intended: if let reply { return reply }; throw URLError(.timedOut)
                case "global.quickconnect.to", "global.quickconnect.cn": return discovery.replacingOccurrences(of: "nas.example", with: "stranger.example")
                case "stranger.example.test":
                    if request.url!.path.contains("pingpong.cgi") { return "{\"success\":true,\"ezid\":\"\(identity)\"}" }
                    if request.url!.path.contains("SYNO.API.Info") { return #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"# }
                    return #"{"success":true,"data":{"sid":"synthetic-sid","synotoken":"synthetic-token"}}"#
                default: throw URLError(.cannotConnectToHost)
                }
            }
            defer { network.invalidateAndCancel() }
            do {
                _ = try await ChatAuthentication(network: network).signIn(address: address, username: "synthetic", password: "synthetic-password", otp: "")
                XCTFail("\(address) signed in to another NAS")
            } catch ChatQuickConnectError.discovery { }
            XCTAssertEqual(requests.hosts.first, intended)
            XCTAssertFalse(requests.hosts.contains("stranger.example.test"), address)
            XCTAssertFalse(requests.hosts.contains(intended.hasSuffix(".cn") ? "global.quickconnect.to" : "global.quickconnect.cn"), address)
        }
    }

    func testASilentOtherRegisterDoesNotHoldUpALocalNameOrAMistypedID() async throws {
        for isLocal in [true, false] {
            let requests = QuickConnectRequests()
            let network = network { request in
                _ = requests.record(request)
                switch request.url?.host {
                case "global.quickconnect.to": return #"{"errno":4}"#
                case "global.quickconnect.cn": throw QuickConnectStub.NoAnswer()
                default:
                    guard isLocal else { throw URLError(.cannotFindHost) }
                    return #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"#
                }
            }
            defer { network.invalidateAndCancel() }
            let started = Date(), resolver = ChatServerResolver(network: network, otherRegisterLimit: 50_000_000)
            do {
                let found = try await resolver.resolveServer("diskstation")
                XCTAssertTrue(isLocal); XCTAssertEqual(found.baseURL.host, "diskstation"); XCTAssertNil(found.quickConnectIdentity)
            } catch ChatQuickConnectError.discovery { XCTAssertFalse(isLocal) }
            XCTAssertLessThan(Date().timeIntervalSince(started), 10, "The request itself would wait for a minute")
            XCTAssertEqual(Array(requests.hosts.prefix(2)), ["global.quickconnect.to", "global.quickconnect.cn"])
        }
    }

    func testASavedSignInAlsoAsksTheOtherRegisterWhenTheFirstFailsOrIsSlow() async throws {
        for slow in [false, true] {
            let requests = QuickConnectRequests()
            let network = network { [discovery, identity] request in
                _ = requests.record(request)
                switch request.url?.host {
                case "global.quickconnect.to": if slow { throw QuickConnectStub.NoAnswer() }; throw URLError(.cannotConnectToHost)
                case "global.quickconnect.cn": return discovery
                default: return "{\"success\":true,\"ezid\":\"\(identity)\"}"
                }
            }
            defer { network.invalidateAndCancel() }
            let started = Date()
            let found = try await ChatServerResolver(network: network, headStart: slow ? 50_000_000 : 60_000_000_000).resolveServer("ExampleID", expectedIdentity: identity)
            XCTAssertEqual(found.baseURL.host, "nas.example.test"); XCTAssertLessThan(Date().timeIntervalSince(started), 10)
            XCTAssertEqual(requests.hosts, ["global.quickconnect.to", "global.quickconnect.cn", "nas.example.test"])
        }
    }

    func testASavedSignInIgnoresAnotherNASWithTheSameID() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery, identity] request in
            _ = requests.record(request)
            switch request.url?.host {
            case "global.quickconnect.to": return discovery.replacingOccurrences(of: "\"abc\"", with: "\"other\"").replacingOccurrences(of: "nas.example", with: "other.example")
            case "global.quickconnect.cn": return discovery
            default: return "{\"success\":true,\"ezid\":\"\(identity)\"}"
            }
        }
        defer { network.invalidateAndCancel() }
        let found = try await ChatServerResolver(network: network).resolveServer("ExampleID", expectedIdentity: identity)
        XCTAssertEqual(found.quickConnectIdentity, identity)
        XCTAssertEqual(requests.hosts, ["global.quickconnect.to", "global.quickconnect.cn", "nas.example.test"], "The other NAS is never contacted")
    }

    func testCancellingTheSearchAsksNobodyElse() async throws {
        let requests = QuickConnectRequests(), asked = expectation(description: "First register asked")
        let network = network { request in _ = requests.record(request); asked.fulfill(); throw QuickConnectStub.NoAnswer() }
        defer { network.invalidateAndCancel() }
        let search = Task { try await ChatServerResolver(network: network).resolveServer("ExampleID") }
        await fulfillment(of: [asked], timeout: 2); search.cancel()
        do { _ = try await search.value; XCTFail("A cancelled search found a NAS") } catch is CancellationError { }
        XCTAssertEqual(requests.hosts, ["global.quickconnect.to"])
    }

    func testLocalNamesUseTheirOwnPortBeforeTheMappedOne() throws {
        let info = try JSONDecoder().decode(ChatQuickConnectInfo.self, from: Data(#"{"errno":0,"server":{"serverID":"abc","ddns":"nas.example.test","fqdn":"NULL","external":{"ip":"203.0.113.9"},"interface":[{"ip":"192.0.2.5"}]},"service":{"port":5001,"ext_port":8443},"smartdns":{"host":"host.test","external":"external.test","lan":["lan-a.test","lan-b.test"],"hole_punch":"punch.test"}}"#.utf8))
        XCTAssertEqual(ChatServerResolver.candidates(info).map { "\($0.host!):\($0.port!)" },
                       ["host.test:8443", "external.test:8443", "lan-a.test:5001", "lan-b.test:5001", "punch.test:8443", "nas.example.test:8443", "203.0.113.9:8443", "192.0.2.5:5001",
                        "lan-a.test:8443", "lan-b.test:8443"])
        XCTAssertTrue(ChatServerResolver.candidates(info).allSatisfy { $0.scheme == "https" })
    }

    func testTheLocalRouteIsFoundWhenTheRouterMapsAnotherPort() async throws {
        let network = network { [identity] request in
            if request.url?.host == "global.quickconnect.to" { return #"{"errno":0,"server":{"serverID":"abc"},"service":{"port":5001,"ext_port":8443},"smartdns":{"host":"host.test","lan":["lan.test"]}}"# }
            guard request.url?.host == "lan.test", request.url?.port == 5001 else { throw URLError(.cannotConnectToHost) }
            return "{\"success\":true,\"ezid\":\"\(identity)\"}"
        }
        defer { network.invalidateAndCancel() }
        let found = try await ChatServerResolver(network: network).resolve("ExampleID")
        XCTAssertEqual(found.absoluteString, "https://lan.test:5001")
    }

    func testLoginOnlyFollowsMatchingNASIdentityAndNeverSendsCredentialsToDiscovery() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery, identity] request in
            let body = requests.record(request)
            XCTAssertEqual(request.url?.scheme, "https")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertFalse(request.url!.absoluteString.contains("synthetic-password"))
            if request.url?.host == "global.quickconnect.to" {
                XCTAssertFalse(body.contains("passwd")); XCTAssertFalse(body.contains("_sid"))
                return discovery
            }
            if request.url!.path.contains("pingpong.cgi") {
                XCTAssertFalse(request.url!.query?.contains("_sid") == true)
                return "{\"success\":true,\"ezid\":\"\(identity)\"}"
            }
            if request.url!.path.contains("SYNO.API.Info") {
                return #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"#
            }
            XCTAssertEqual(request.url?.host, "nas.example.test")
            XCTAssertTrue(body.contains("passwd=synthetic-password"))
            return #"{"success":true,"data":{"sid":"synthetic-sid","synotoken":"synthetic-token"}}"#
        }
        let account = try await ChatAuthentication(network: network).signIn(address: "http://QuickConnect.to/ExampleID",
            username: "synthetic", password: "synthetic-password", otp: "")
        XCTAssertEqual(account.connectionAddress, "ExampleID")
        XCTAssertEqual(account.serverIdentity, identity)
        XCTAssertEqual(account.session.baseURL.host, "nas.example.test")
        XCTAssertEqual(requests.hosts, ["global.quickconnect.to", "nas.example.test", "nas.example.test", "nas.example.test"])
    }

    func testMismatchedCandidateCannotReceiveAuthDiscoveryOrLogin() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery] request in
            _ = requests.record(request)
            if request.url?.host == "global.quickconnect.to" { return discovery }
            XCTAssertTrue(request.url!.path.contains("pingpong.cgi"))
            return #"{"success":true,"ezid":"different-nas"}"#
        }
        do {
            _ = try await ChatAuthentication(network: network).signIn(address: "ExampleID", username: "synthetic", password: "synthetic-password", otp: "")
            XCTFail("Mismatched NAS must reject login")
        } catch ChatQuickConnectError.trustedConnection { }
        XCTAssertEqual(requests.hosts.count, 3, "Direct failure may request relay metadata, never auth")
    }

    func testSavedIdentityChangeIsRejectedBeforeContactingAnyCandidate() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery] request in _ = requests.record(request); return discovery }
        defer { network.invalidateAndCancel() }
        do {
            _ = try await ChatServerResolver(network: network).resolveServer("ExampleID", expectedIdentity: "previous-nas")
            XCTFail("Changed saved identity must fail closed")
        } catch ChatQuickConnectError.trustedConnection { }
        XCTAssertEqual(requests.hosts, ["global.quickconnect.to", "global.quickconnect.cn"], "Only the two registers are asked")
    }

    func testUntrustedCandidateConnectionCannotReceiveCredentials() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery] request in
            _ = requests.record(request)
            if request.url?.host == "global.quickconnect.to" { return discovery }
            throw URLError(.serverCertificateUntrusted)
        }
        defer { network.invalidateAndCancel() }
        do {
            _ = try await ChatServerResolver(network: network).resolve("ExampleID")
            XCTFail("Untrusted TLS must not be bypassed")
        } catch ChatQuickConnectError.trustedConnection { }
        XCTAssertEqual(requests.hosts.count, 3, "Relay metadata fallback carries no credentials")
    }

    func testRegionalDiscoverySkipsNonSynologyControlHost() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery, identity] request in
            _ = requests.record(request)
            switch request.url?.host {
            case "global.quickconnect.to": return #"{"errno":1,"sites":["attacker.example.test","us.quickconnect.to"]}"#
            case "us.quickconnect.to": return discovery
            case "nas.example.test": return "{\"success\":true,\"ezid\":\"\(identity)\"}"
            default: XCTFail("Unapproved control host"); throw URLError(.badURL)
            }
        }
        defer { network.invalidateAndCancel() }
        let result = try await ChatServerResolver(network: network).resolve("ExampleID")
        XCTAssertEqual(result.host, "nas.example.test")
        XCTAssertEqual(requests.hosts, ["global.quickconnect.to", "us.quickconnect.to", "nas.example.test"])
    }

    func testCandidatesRejectEmbeddedURLsAndCredentialsAndDeduplicate() throws {
        let info = try JSONDecoder().decode(ChatQuickConnectInfo.self, from: Data(#"{"errno":0,"server":{"serverID":"abc","ddns":"nas.example.test","fqdn":"nas.example.test","external":{"ip":"user@evil.test"}},"service":{"port":443},"smartdns":{"host":"https://evil.test/path","lan":["bad host"]}}"#.utf8))
        let candidates = ChatServerResolver.candidates(info)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.scheme, "https")
        XCTAssertEqual(candidates.first?.host, "nas.example.test")
    }

    func testOlderSavedDirectAccountStillDecodesWithoutQuickConnectFields() throws {
        let data = Data(#"{"session":{"baseURL":"https://nas.example.test","sid":"synthetic-sid","synoToken":"synthetic-token"},"username":"synthetic","importedFromOfficialApp":false}"#.utf8)
        let account = try JSONDecoder().decode(ChatAccount.self, from: data)
        XCTAssertNil(account.connectionAddress)
        XCTAssertNil(account.serverIdentity)
        XCTAssertNil(account.session.tlsServerName)
        XCTAssertFalse(account.importedFromOfficialApp)
    }

    func testRelayFallbackValidatesNASBeforeLoginAndCarriesTLSIdentity() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery, identity] request in
            let body = requests.record(request)
            if request.url?.host == "global.quickconnect.to" {
                XCTAssertFalse(body.contains("passwd")); XCTAssertFalse(body.contains("_sid"))
                if body.contains("request_tunnel") { return #"{"errno":0,"server":{"serverID":"abc"},"service":{"port":443,"relay_ip":"203.0.113.10","relay_port":62443}}"# }
                return discovery
            }
            if request.url?.host == "nas.example.test" {
                XCTAssertTrue(request.url!.path.contains("pingpong.cgi")); return #"{"success":true,"ezid":"wrong"}"#
            }
            XCTAssertEqual(request.url?.host, "203.0.113.10")
            if request.url!.path.contains("pingpong.cgi") {
                XCTAssertFalse(body.contains("passwd")); XCTAssertFalse(request.url?.query?.contains("_sid") == true)
                return "{\"success\":true,\"ezid\":\"\(identity)\"}"
            }
            if request.url!.path.contains("SYNO.API.Info") { return #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"# }
            XCTAssertTrue(body.contains("passwd=synthetic-password"))
            return #"{"success":true,"data":{"sid":"s","synotoken":"s"}}"#
        }
        let account = try await ChatAuthentication(network: network).signIn(address: "ExampleID", username: "synthetic", password: "synthetic-password", otp: "")
        XCTAssertEqual(account.session.tlsServerName, "nas.example.test")
        XCTAssertEqual(account.serverIdentity, identity)
        XCTAssertEqual(account.session.baseURL.absoluteString, "https://203.0.113.10:62443")
        XCTAssertEqual(requests.hosts.filter { $0 == "203.0.113.10" }.count, 3)
    }

    func testInvalidOrDifferentNASRelayMetadataCannotContactRelay() async throws {
        let tunnels = [
            #"{"errno":0,"server":{"serverID":"different"},"service":{"port":443,"relay_ip":"203.0.113.10","relay_port":62443}}"#,
            #"{"errno":0,"server":{"serverID":"abc"},"service":{"port":443,"relay_ip":"https://bad.test","relay_port":62443}}"#,
            #"{"errno":0,"server":{"serverID":"abc"},"service":{"port":443,"relay_ip":"203.0.113.10","relay_port":0}}"#
        ]
        for tunnel in tunnels {
            let requests = QuickConnectRequests()
            let network = network { [discovery] request in
                let body = requests.record(request)
                XCTAssertEqual(request.url?.host, "global.quickconnect.to")
                return body.contains("request_tunnel") ? tunnel : discovery
            }
            defer { network.invalidateAndCancel() }
            do { _ = try await ChatServerResolver(network: network).resolveServer("ExampleID", relayOnly: true); XCTFail("Invalid relay must be rejected") }
            catch ChatQuickConnectError.trustedConnection { }
            XCTAssertEqual(requests.hosts.count, 2)
        }
    }

    func testRelayNASMismatchCannotReceiveLoginOrAuthDiscovery() async throws {
        let requests = QuickConnectRequests()
        let network = network { [discovery] request in
            let body = requests.record(request)
            if request.url?.host == "global.quickconnect.to" {
                return body.contains("request_tunnel") ? #"{"errno":0,"server":{"serverID":"abc"},"service":{"port":443,"relay_ip":"203.0.113.10","relay_port":62443}}"# : discovery
            }
            XCTAssertTrue(request.url!.path.contains("pingpong.cgi"))
            XCTAssertFalse(body.contains("passwd"))
            return #"{"success":true,"ezid":"wrong-nas"}"#
        }
        do { _ = try await ChatAuthentication(network: network).signIn(address: "ExampleID", username: "synthetic", password: "synthetic-password", otp: ""); XCTFail("Wrong NAS must fail") }
        catch ChatQuickConnectError.trustedConnection { }
        XCTAssertEqual(requests.hosts.count, 4)
    }
}

private final class QuickConnectRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var hosts: [String] { lock.lock(); defer { lock.unlock() }; return values }
    func record(_ request: URLRequest) -> String {
        lock.lock(); values.append(request.url?.host ?? ""); lock.unlock()
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
private final class QuickConnectStub: URLProtocol {
    struct NoAnswer: Error { }
    static var handler: ((URLRequest) throws -> String)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unknown) }
            let response = try handler(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(response.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch is NoAnswer {
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}
