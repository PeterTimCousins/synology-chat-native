import CryptoKit
import Foundation

enum ChatQuickConnectError: LocalizedError {
    case invalidID, discovery, trustedConnection
    var errorDescription: String? {
        switch self {
        case .invalidID: return NativeLocalizedStrings.text("Enter a valid QuickConnect ID or a direct HTTPS server address.")
        case .discovery: return NativeLocalizedStrings.text("QuickConnect could not find this NAS. Check the ID and try again.")
        case .trustedConnection: return NativeLocalizedStrings.text("QuickConnect found the NAS, but could not establish a trusted HTTPS connection. Try its direct HTTPS address.")
        }
    }
}

struct ChatQuickConnectAddress: Equatable {
    let id: String
    let discoveryHost: String
    /// Synology keeps separate registers for `.to` and `.cn`, and the same ID can name a different NAS in each.
    /// A bare ID, as typed or as kept with a saved sign-in, does not say which register is meant.
    let isBareID: Bool
    var otherDiscoveryHost: String { discoveryHost.hasSuffix(".cn") ? "global.quickconnect.to" : "global.quickconnect.cn" }
    static func parse(_ input: String) throws -> Self? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let validID: (String) -> Bool = { $0.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$", options: .regularExpression) != nil }
        if !text.contains("://"), validID(text), text.lowercased() != "localhost" {
            return .init(id: text, discoveryHost: "global.quickconnect.to", isBareID: true)
        }
        let candidate = text.contains("://") ? text : "https://" + text
        guard let url = URLComponents(string: candidate), let host = url.host?.lowercased() else { return nil }
        let isRoot = host == "quickconnect.to" || host == "quickconnect.cn"
        let isSubdomain = host.hasSuffix(".quickconnect.to") || host.hasSuffix(".quickconnect.cn")
        guard isRoot || isSubdomain else { return nil }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil,
              isSubdomain || url.port == nil else { throw ChatQuickConnectError.invalidID }
        let pieces = url.path.split(separator: "/")
        let labels = host.split(separator: ".")
        // An address copied from the browser can lead straight to the NAS, as in 192-168-1-5.id.direct.quickconnect.to.
        let isDirect = labels.count == 5 && labels[2] == "direct"
        let id = isRoot ? pieces.first.map(String.init) : labels[isDirect ? 1 : 0].description
        // A browser may show the region after the ID, as in id.us2.quickconnect.to.
        let hasRegion = labels.count == 4 && labels[1].range(of: "^[a-z]+[0-9]*$", options: .regularExpression) != nil
        guard let id, validID(id), !isRoot || pieces.count == 1,
              isRoot || labels.count == 3 || isDirect || hasRegion else { throw ChatQuickConnectError.invalidID }
        return .init(id: id, discoveryHost: host.hasSuffix(".cn") ? "global.quickconnect.cn" : "global.quickconnect.to", isBareID: false)
    }
}

struct ChatQuickConnectInfo: Decodable {
    struct Server: Decodable {
        struct External: Decodable { let ip: String? }
        struct Interface: Decodable { let ip: String? }
        let serverID: String
        let ddns: String?
        let fqdn: String?
        let external: External?
        let interface: [Interface]?
    }
    struct Service: Decodable { let port: Int; let ext_port: Int?; let relay_ip: String?; let relay_port: Int? }
    struct Environment: Decodable { let control_host: String? }
    struct SmartDNS: Decodable { let host: String?; let external: String?; let lan: [String]?; let hole_punch: String? }
    let errno: Int
    let sites: [String]?
    let server: Server?
    let service: Service?
    let smartdns: SmartDNS?
    let env: Environment?
}

struct ChatResolvedServer {
    let baseURL: URL
    let quickConnectIdentity: String?
    let tlsServerName: String?
    init(baseURL: URL, quickConnectIdentity: String?, tlsServerName: String? = nil) {
        self.baseURL = baseURL; self.quickConnectIdentity = quickConnectIdentity; self.tlsServerName = tlsServerName
    }
}

/// QuickConnect discovery contains no account credentials. A candidate must pass
/// normal TLS validation and the NAS identity check before it can receive a login.
final class ChatServerResolver {
    private let network: URLSession
    private let ownsNetwork: Bool
    private let headStart: UInt64
    private let otherRegisterLimit: UInt64
    /// `headStart` is how long the likely register may take before a saved sign-in asks the other one too, and
    /// `otherRegisterLimit` how long a new sign-in waits for the other one. Both are in nanoseconds.
    init(network: URLSession? = nil, headStart: UInt64 = 2_000_000_000, otherRegisterLimit: UInt64 = 5_000_000_000) {
        ownsNetwork = network == nil
        self.headStart = headStart; self.otherRegisterLimit = otherRegisterLimit
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.urlCache = nil
        config.timeoutIntervalForRequest = 10; config.timeoutIntervalForResource = 20
        self.network = network ?? URLSession(configuration: config, delegate: NoChatRedirects(), delegateQueue: nil)
    }
    deinit { if ownsNetwork { network.invalidateAndCancel() } }

    func resolve(_ address: String) async throws -> URL { try await resolveServer(address).baseURL }

    func resolveServer(_ address: String, expectedIdentity: String? = nil, relayOnly: Bool = false) async throws -> ChatResolvedServer {
        guard let quick = try ChatQuickConnectAddress.parse(address) else {
            let typed = try ChatAuthentication.serverURL(address)
            return .init(baseURL: try await ChatServerPortDiscovery.resolve(typed, network: network), quickConnectIdentity: nil)
        }
        do { return try await resolveQuickConnect(quick, expectedIdentity: expectedIdentity, relayOnly: relayOnly) }
        catch ChatQuickConnectError.discovery {
            // A bare name can also be a computer on this network. A saved QuickConnect
            // sign-in never takes this route, because only QuickConnect names its NAS.
            guard expectedIdentity == nil, !relayOnly, address.trimmingCharacters(in: .whitespacesAndNewlines) == quick.id,
                  let host = URL(string: "https://" + quick.id),
                  let found = try? await ChatServerPortDiscovery.resolve(host, network: network) else {
                try Task.checkCancellation()
                throw ChatQuickConnectError.discovery
            }
            return .init(baseURL: found, quickConnectIdentity: nil)
        }
    }

    private func resolveQuickConnect(_ quick: ChatQuickConnectAddress, expectedIdentity: String?, relayOnly: Bool) async throws -> ChatResolvedServer {
        let registration = try await findRegistration(quick, expectedIdentity: expectedIdentity)
        let server = registration.server, expected = registration.identity, controlHost = registration.controlHost
        let candidates = relayOnly ? [] : Self.candidates(registration.info)
        let network = network
        let selected = await withTaskGroup(of: URL?.self, returning: URL?.self) { group in
            // Enough for a NAS with several network ports, without letting one answer start any number of requests.
            for candidate in candidates.prefix(16) {
                group.addTask {
                    await Self.matchesIdentity(candidate, expected: expected, network: network) ? candidate : nil
                }
            }
            for await candidate in group {
                if let candidate { group.cancelAll(); return candidate }
            }
            return nil
        }
        try Task.checkCancellation()
        if let selected { return .init(baseURL: selected, quickConnectIdentity: expected) }
        let tunnel = try await discover(quick, host: controlHost, command: "request_tunnel")
        try Task.checkCancellation()
        guard tunnel.errno == 0, tunnel.server?.serverID == server.serverID,
              let host = tunnel.service?.relay_ip, host.range(of: "^[A-Za-z0-9.:-]+$", options: .regularExpression) != nil,
              let port = tunnel.service?.relay_port, (1...65535).contains(port) else { throw ChatQuickConnectError.trustedConnection }
        var parts = URLComponents(); parts.scheme = "https"; parts.host = host; parts.port = port
        guard let endpoint = parts.url else { throw ChatQuickConnectError.trustedConnection }
        // Use only names advertised by the initial trusted discovery, never a name
        // supplied by an unauthenticated relay or a certificate's own subject.
        for name in [server.ddns, server.fqdn].compactMap({ $0 }) {
            guard let identity = ChatTLSIdentity(origin: endpoint, serverName: name) else { continue }
            let config = network.configuration
            config.httpShouldSetCookies = false; config.urlCache = nil
            let relayNetwork = URLSession(configuration: config, delegate: NoChatRedirects(tlsIdentity: identity), delegateQueue: nil)
            let matches = await Self.matchesIdentity(endpoint, expected: expected, network: relayNetwork)
            relayNetwork.invalidateAndCancel()
            try Task.checkCancellation()
            if matches { return .init(baseURL: endpoint, quickConnectIdentity: expected, tlsServerName: name) }
        }
        throw ChatQuickConnectError.trustedConnection
    }

    private struct Registration {
        let info: ChatQuickConnectInfo
        let server: ChatQuickConnectInfo.Server
        let controlHost: String
        var identity: String { ChatServerResolver.legacyIdentity(server.serverID) }
    }

    /// The register answered that it does not know the ID, which a failed or missing answer does not say.
    private struct UnknownID: Error { }
    private static let unknownIDCode = 4

    /// The official client asks both registers at once. Here a new sign-in has no saved identity to tell two NASes with
    /// the same ID apart, and its password goes to the NAS that is found. So the other register is asked only when the
    /// address does not name one and the first has answered that it does not know the ID.
    private func findRegistration(_ quick: ChatQuickConnectAddress) async throws -> Registration {
        do { return try await registration(quick, host: quick.discoveryHost) }
        catch is UnknownID {
            guard quick.isBareID else { throw ChatQuickConnectError.discovery }
            let limit = otherRegisterLimit
            // Often a computer on this network or a mistyped ID, so a register that does not answer must not hold it up.
            let found = await withTaskGroup(of: Registration?.self, returning: Registration?.self) { group in
                group.addTask { try? await self.registration(quick, host: quick.otherDiscoveryHost) }
                group.addTask { try? await Task.sleep(nanoseconds: limit); return nil }
                defer { group.cancelAll() }
                return await group.next() ?? nil
            }
            try Task.checkCancellation()
            guard let found else { throw ChatQuickConnectError.discovery }
            return found
        }
    }

    /// For a saved sign-in the likely register gets a head start, so the other normally never sees the ID, but an
    /// unreachable or unhelpful first answer does not end the search. Only the saved NAS is accepted from either.
    private func findRegistration(_ quick: ChatQuickConnectAddress, expectedIdentity: String?) async throws -> Registration {
        guard let expectedIdentity else { return try await findRegistration(quick) }
        enum Step { case answer(Registration?), overdue }
        let headStart = headStart
        let result = await withTaskGroup(of: Step.self, returning: (found: Registration?, mismatched: Bool).self) { group in
            var other: String? = quick.otherDiscoveryHost, waiting = 1, mismatched = false
            group.addTask { .answer(try? await self.registration(quick, host: quick.discoveryHost)) }
            group.addTask { try? await Task.sleep(nanoseconds: headStart); return .overdue }
            while waiting > 0, let step = await group.next() {
                if case .answer(let answer) = step {
                    waiting -= 1
                    if let answer {
                        if answer.identity == expectedIdentity { group.cancelAll(); return (answer, false) }
                        // The same ID can name a different NAS in the other register.
                        mismatched = true
                    }
                }
                if let host = other, !Task.isCancelled {
                    other = nil; waiting += 1
                    group.addTask { .answer(try? await self.registration(quick, host: host)) }
                }
            }
            group.cancelAll()
            return (nil, mismatched)
        }
        try Task.checkCancellation()
        guard let found = result.found else { throw result.mismatched ? ChatQuickConnectError.trustedConnection : .discovery }
        return found
    }

    private func registration(_ quick: ChatQuickConnectAddress, host: String) async throws -> Registration {
        var info = try await discover(quick, host: host)
        var controlHost = host
        if info.errno != 0 {
            var found: ChatQuickConnectInfo?
            let sites = info.sites ?? []
            var unknown = info.errno == Self.unknownIDCode && sites.count <= 4
            for site in sites.prefix(4) where Self.isControlHost(site) {
                let regional = try? await discover(quick, host: site)
                if let regional, regional.errno == 0 { found = regional; controlHost = site; break }
                if regional?.errno != Self.unknownIDCode { unknown = false }
            }
            guard let found else { if unknown { throw UnknownID() }; throw ChatQuickConnectError.discovery }
            info = found
        }
        guard let server = info.server, !server.serverID.isEmpty else { throw ChatQuickConnectError.discovery }
        if let host = info.env?.control_host, Self.isControlHost(host) { controlHost = host }
        return .init(info: info, server: server, controlHost: controlHost)
    }

    private func discover(_ quick: ChatQuickConnectAddress, host: String, command: String = "get_server_info") async throws -> ChatQuickConnectInfo {
        try Task.checkCancellation()
        guard Self.isControlHost(host), let url = URL(string: "https://\(host)/Serv.php") else { throw ChatQuickConnectError.discovery }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["version": 1, "command": command, "serverID": quick.id,
                                                                       "id": "dsm_portal_https", "get_ca_fingerprints": true])
        do {
            let (data, response) = try await network.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ChatQuickConnectError.discovery }
            return try JSONDecoder().decode(ChatQuickConnectInfo.self, from: data)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ChatQuickConnectError.discovery
        }
    }

    static func isControlHost(_ host: String) -> Bool {
        host.range(of: "^[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.quickconnect\\.(?:to|cn)$", options: .regularExpression) != nil
    }

    static func candidates(_ info: ChatQuickConnectInfo) -> [URL] {
        guard let server = info.server, let service = info.service else { return [] }
        let externalPort = (service.ext_port ?? 0) > 0 ? service.ext_port! : service.port
        // SmartDNS names come first, as in the official client. A local name leads straight to the NAS, so it takes the
        // port the NAS itself uses; the others pass through the router and take the port that the router maps.
        let lan = info.smartdns?.lan ?? []
        var hosts: [(String?, Int)] = [(info.smartdns?.host, externalPort), (info.smartdns?.external, externalPort)]
        hosts += lan.map { ($0, service.port) }
        hosts += [(info.smartdns?.hole_punch, externalPort), (server.ddns, externalPort), (server.fqdn, externalPort),
                  (server.external?.ip, externalPort)]
        hosts += (server.interface ?? []).map { ($0.ip, service.port) }
        // Not in the official client: a NAS that also answers locally on the mapped port.
        hosts += lan.map { ($0, externalPort) }
        var seen: Set<URL> = []
        return hosts.compactMap { host, port in
            guard let host, host != "NULL", !host.isEmpty, (1...65535).contains(port),
                  host.range(of: "^[A-Za-z0-9.:-]+$", options: .regularExpression) != nil else { return nil }
            var parts = URLComponents(); parts.scheme = "https"; parts.host = host; parts.port = port
            guard let url = parts.url, seen.insert(url).inserted else { return nil }
            return url
        }
    }

    static func legacyIdentity(_ serverID: String) -> String {
        // Compatibility checksum used by Synology's connector, not a password hash or TLS substitute.
        Insecure.MD5.hash(data: Data(serverID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the address in use still leads to this NAS. A slow answer counts as none, because another way may be faster.
    static func stillAnswers(_ address: URL, expected: String, network: URLSession, within limit: UInt64 = 3_000_000_000) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await matchesIdentity(address, expected: expected, network: network) }
            group.addTask { try? await Task.sleep(nanoseconds: limit); return false }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    static func matchesIdentity(_ candidate: URL, expected: String, network: URLSession) async -> Bool {
        struct Ping: Decodable { let success: Bool; let ezid: String? }
        var parts = URLComponents(url: candidate.appendingPathComponent("webman/pingpong.cgi"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [.init(name: "quickconnect", value: "true")]
        var request = URLRequest(url: parts.url!); request.timeoutInterval = 6
        do {
            let (data, response) = try await network.data(for: request)
            guard !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
            let ping = try JSONDecoder().decode(Ping.self, from: data)
            return ping.success && ping.ezid?.lowercased() == expected
        } catch { return false }
    }
}
