import Foundation
import Security

struct ChatAccount: Codable {
    enum SessionStorage: Equatable {
        case keychain, memory
    }
    // The sign-in route determines storage. Persisted data cannot choose a cleanup path.
    private enum CodingKeys: String, CodingKey {
        case session, username, importedFromOfficialApp, connectionAddress, serverIdentity
    }
    var sessionStorage: SessionStorage = .keychain
    let session: ChatSession
    let username: String
    let importedFromOfficialApp: Bool
    let connectionAddress: String?
    let serverIdentity: String?
    init(session: ChatSession, username: String, importedFromOfficialApp: Bool,
         connectionAddress: String? = nil, serverIdentity: String? = nil, sessionStorage: SessionStorage = .keychain) {
        self.session = session; self.username = username; self.importedFromOfficialApp = importedFromOfficialApp
        self.connectionAddress = connectionAddress; self.serverIdentity = serverIdentity
        self.sessionStorage = sessionStorage
    }
}

/// The desktop client's guest checkbox selects the same Auth v6 route with a
/// guest_ account name. Keep that canonical identity in saved sessions too, so
/// directory lookup and account-scoped local state use the authenticated user.
struct ChatSignInIdentity: Equatable {
    let address: String
    let username: String
    let asGuest: Bool
    var canonicalUsername: String {
        guard asGuest else { return username }
        if username.lowercased().hasPrefix("guest_") { return "guest_" + username.dropFirst(6) }
        return "guest_" + username
    }
}

/// A verification code belongs to the exact form identity which requested it.
/// Changing server, username or login mode must not reuse the pending code.
struct ChatSignInChallenge {
    let identity: ChatSignInIdentity
    func verificationCode(_ value: String, for current: ChatSignInIdentity) -> String {
        current == identity ? value : ""
    }
}

enum ChatSignInError: LocalizedError {
    case invalidAddress, credentials, otpRequired, otpInvalid, rejected(Int), response, connection, storage, sessionRequired
    case serverNotFound

    /// The state of the account or connection, which another code cannot change.
    static let accountReasons: [Int: String] = [
        160: "This account does not have permission to use Synology Chat. Contact your administrator.",
        401: "This account is turned off. Contact your administrator.",
        402: "This account does not have permission to sign in. Contact your administrator.",
        405: "This account cannot sign in through this address. Contact your administrator.",
        407: "Too many failed sign-ins. Wait and try again, or contact your administrator.",
        408: "Your password has expired and you cannot change it yourself. Contact your administrator.",
        409: "Your password has expired. Change it in DSM, then sign in again.",
        410: "You must change your password. Change it in DSM, then sign in again.",
        411: "This account is locked. Wait and try again, or contact your administrator.",
    ]
    /// A pending code request no longer applies after these.
    var endsVerification: Bool {
        switch self {
        case .credentials, .rejected(105): return true
        case .rejected(let code): return Self.accountReasons[code] != nil
        default: return false
        }
    }
    var errorDescription: String? {
        switch self {
        case .invalidAddress: return NativeLocalizedStrings.text("Enter a direct HTTPS server address, including its port, or a QuickConnect ID.")
        case .credentials: return NativeLocalizedStrings.text("The username or password was not accepted.")
        case .otpRequired: return NativeLocalizedStrings.text("Enter your verification code to finish signing in.")
        case .otpInvalid: return NativeLocalizedStrings.text("The verification code was not accepted. Enter a current code and try again.")
        case .rejected(105): return ChatAPIError.server(105).errorDescription
        case .rejected(let code) where Self.accountReasons[code] != nil: return NativeLocalizedStrings.text(Self.accountReasons[code]!)
        case .serverNotFound: return NativeLocalizedStrings.text("There is no Synology sign-in at this address. Check the address, or add its port.")
        case .rejected(let code): return NativeLocalizedStrings.integer("Sign-in was rejected by the server (%lld).",Int64(code))
        case .response: return NativeLocalizedStrings.text("The server returned an unexpected sign-in response.")
        case .connection: return NativeLocalizedStrings.text("Could not connect securely to the server. Check the address and certificate.")
        case .storage: return NativeLocalizedStrings.text("Could not save this sign-in in macOS Keychain.")
        case .sessionRequired: return NativeLocalizedStrings.text("Sign in to Synology Chat to connect.")
        }
    }
}

/// The app connects with its own sign-in only. An early test version could borrow the official app's session,
/// so a saved account that is marked that way is refused.
enum ChatConnectionAccount {
    static func select(supplied: ChatAccount?, current: ChatAccount?) throws -> ChatAccount {
        guard let account = supplied ?? current, !account.importedFromOfficialApp else { throw ChatSignInError.sessionRequired }
        return account
    }
}

final class ChatAuthentication {
    private let network: URLSession
    private let deviceTrust: (any ChatDeviceTrustStore)?
    /// Set when the last sign-in stopped for a verification code.
    private(set) var codeStep: ChatSignInCodeStep?
    /// The last sign-in worked, but this Mac's trust could not be updated.
    private(set) var deviceTrustWarning: String?
    private let sessionCheckDelays: [TimeInterval]
    /// Trust is off unless a store is given, so nothing reaches the Keychain by default.
    init(network: URLSession? = nil, deviceTrust: (any ChatDeviceTrustStore)? = nil, sessionCheckDelays: [TimeInterval] = [0, 0.5, 1.5]) {
        self.deviceTrust = deviceTrust
        self.sessionCheckDelays = sessionCheckDelays
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 45
        self.network = network ?? URLSession(configuration: config, delegate: NoChatRedirects(), delegateQueue: nil)
    }
    deinit { network.invalidateAndCancel() }

    static func serverURL(_ address: String) throws -> URL {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard var url = URLComponents(string: input), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, !host.hasSuffix("quickconnect.to"), !host.hasSuffix("quickconnect.cn"), host.contains(".") || host.contains(":") || host == "localhost" || url.port != nil || trimmed.contains("://") else {
            throw ChatSignInError.invalidAddress
        }
        url.query = nil; url.fragment = nil
        if url.path.hasSuffix(".cgi") || url.path.hasSuffix(".html") { throw ChatSignInError.invalidAddress }
        guard let result = url.url else { throw ChatSignInError.invalidAddress }
        return result
    }

    static func infoRequest(_ baseURL: URL, query: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("webapi/query.cgi/SYNO.API.Info"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = ChatAPIClient.formEncode(["api": "SYNO.API.Info", "method": "query", "version": "1", "query": query]).data(using: .utf8)
        return request
    }

    static func isSafePath(_ path: String) -> Bool {
        !path.contains("/") && !path.contains("..") && !path.contains("?") && !path.contains("#")
    }

    /// A relay needs its own session, which checks the certificate against the NAS name.
    func withNetwork<T>(for server: ChatResolvedServer, _ body: (URLSession) async throws -> T) async throws -> T {
        guard let name = server.tlsServerName else { return try await body(network) }
        let relay = URLSession(configuration: network.configuration,
            delegate: NoChatRedirects(tlsIdentity: ChatTLSIdentity(origin: server.baseURL, serverName: name)), delegateQueue: nil)
        defer { relay.invalidateAndCancel() }
        return try await body(relay)
    }

    func signIn(address: String, username: String, password: String, otp: String, asGuest: Bool = false,
                trustDevice: Bool = false) async throws -> ChatAccount {
        codeStep = nil; deviceTrustWarning = nil
        let identity = ChatSignInIdentity(address: address, username: username, asGuest: asGuest)
        let quick = try ChatQuickConnectAddress.parse(address)
        let resolved = try await ChatServerResolver(network: network).resolveServer(address)
        try Task.checkCancellation()
        return try await withNetwork(for: resolved) { loginNetwork in
            try await signIn(to: resolved, identity: identity, quickConnectID: quick?.id, password: password, otp: otp,
                             trustDevice: trustDevice, using: loginNetwork)
        }
    }

    private func signIn(to resolved: ChatResolvedServer, identity: ChatSignInIdentity, quickConnectID: String?, password: String,
                        otp: String, trustDevice: Bool, repeated: Bool = false, using loginNetwork: URLSession) async throws -> ChatAccount {
        let baseURL = resolved.baseURL
        // Auth metadata does not request JSON parameter encoding. Use its discovered path, not a fixed DSM path.
        struct Discovery: Decodable { let success: Bool; let data: [String: ChatAPIEndpoint]? }
        let info: Discovery = try await request(Self.infoRequest(baseURL, query: "SYNO.API.Auth," + Self.emergencyCodeAPI + "," + Self.sessionCheckAPI), using: loginNetwork)
        guard info.success, let endpoint = info.data?["SYNO.API.Auth"], endpoint.minVersion <= 6, endpoint.maxVersion >= 6,
              Self.isSafePath(endpoint.path) else {
            throw ChatSignInError.response
        }
        let trustKey = ChatDeviceTrust.key(for: resolved, username: identity.canonicalUsername)
        // An unreadable entry only means that the server asks for a code.
        let trusted = try? await deviceTrust?.load(trustKey)
        try Task.checkCancellation()
        let requestsTrust = trustDevice && !otp.isEmpty && deviceTrust != nil
        let deviceName = trusted?.deviceName ?? ChatDeviceTrust.makeDeviceName()
        var url = URLComponents(url: baseURL.appendingPathComponent("webapi/" + endpoint.path + "/SYNO.API.Auth"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "enable_syno_token", value: "yes")]
        var login = URLRequest(url: url.url!)
        login.httpMethod = "POST"
        login.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        var fields = ["api": "SYNO.API.Auth", "method": "login", "version": "6", "account": identity.canonicalUsername,
                      "passwd": password, "format": "sid", "session": "chat", "enable_syno_token": "yes"]
        if !otp.isEmpty { fields["otp_code"] = otp }
        if requestsTrust { fields["enable_device_token"] = "yes"; fields["device_name"] = deviceName }
        if let trusted { fields["device_id"] = trusted.deviceID; fields["device_name"] = deviceName }
        login.httpBody = ChatAPIClient.formEncode(fields).data(using: .utf8)
        struct Login: Decodable {
            struct Payload: Decodable { let sid: String; let synotoken: String?; let did: String? }
            struct Failure: Decodable { let code: Int }
            let success: Bool; let data: Payload?; let error: Failure?
        }
        let result: Login = try await request(login, using: loginNetwork)
        guard result.success else {
            let code = result.error?.code
            ChatLog.note("Sign-in refused with code", code: code ?? -1)
            if let code, [403, 404, 406].contains(code) {
                codeStep = .init(emergencyCode: Self.emergencyCodeRoute(server: resolved, endpoint: info.data?[Self.emergencyCodeAPI],
                                                                        username: identity.username), wasTrusted: trusted != nil)
            }
            switch code {
            case 400: throw ChatSignInError.credentials
            case 403, 406: throw ChatSignInError.otpRequired // 406: the server requires two-step verification.
            case 404: throw ChatSignInError.otpInvalid
            default: throw ChatSignInError.rejected(result.error?.code ?? -1)
            }
        }
        guard let payload = result.data, !payload.sid.isEmpty else { throw ChatSignInError.response }
        ChatSessionLog.note("created by a new sign-in")
        var savedTrust = false
        if let deviceTrust {
            do {
                if let id = payload.did, !id.isEmpty, requestsTrust || (otp.isEmpty && trusted != nil) {
                    try await deviceTrust.save(.init(deviceID: id, deviceName: deviceName), for: trustKey)
                    savedTrust = true
                } else if !otp.isEmpty, !trustDevice, trusted != nil {
                    // A code entered without the tick ends the earlier trust.
                    try await deviceTrust.remove(trustKey)
                }
            } catch {
                deviceTrustWarning = "Signed in, but this Mac’s trust could not be updated in Keychain. You may need a verification code again next time."
            }
        }
        let session = ChatSession(baseURL: baseURL, sid: payload.sid, synoToken: ChatSession.usableToken(payload.synotoken), tlsServerName: resolved.tlsServerName)
        if let code = try await refusal(of: session, endpoint: info.data?[Self.sessionCheckAPI], using: loginNetwork) {
            // A verification code works once, so only a password or a trusted Mac can sign in again by itself.
            guard !repeated, otp.isEmpty || savedTrust else { throw ChatSignInError.rejected(code) }
            ChatSessionLog.note("replaced by a second sign-in")
            return try await signIn(to: resolved, identity: identity, quickConnectID: quickConnectID, password: password, otp: "",
                                    trustDevice: false, repeated: true, using: loginNetwork)
        }
        // A bare name can reach a NAS directly when it is not a QuickConnect ID.
        return ChatAccount(session: session, username: identity.canonicalUsername,
                           importedFromOfficialApp: false, connectionAddress: resolved.quickConnectIdentity == nil ? nil : quickConnectID, serverIdentity: resolved.quickConnectIdentity)
    }

    private static let sessionCheckAPI = "SYNO.Chat.Misc"

    /// A NAS can accept a password and then not know the session it has just made (error 119). Ask once before
    /// the session is saved or used. Only that answer counts: any other problem is for the connection to explain.
    private func refusal(of session: ChatSession, endpoint: ChatAPIEndpoint?, using network: URLSession) async throws -> Int? {
        guard let endpoint, endpoint.minVersion <= 1, endpoint.maxVersion >= 1, Self.isSafePath(endpoint.path) else { return nil }
        struct Reply: Decodable { struct Failure: Decodable { let code: Int }; let success: Bool; let error: Failure? }
        guard var check = try? ChatAPIClient(session: session).makeRequest(api: Self.sessionCheckAPI, method: "acl", version: 1, path: endpoint.path,
                                                                          parameters: [:], jsonParameters: endpoint.requestFormat == "JSON") else { return nil }
        check.timeoutInterval = 10
        var refused: Int?
        for (attempt, delay) in sessionCheckDelays.enumerated() {
            if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            let reply: Reply
            do { reply = try await request(check, using: network) }
            catch is CancellationError { throw CancellationError() }
            catch { try Task.checkCancellation(); return nil }
            guard !reply.success, let code = reply.error?.code, ChatAPIError.server(code).isExpiredSession else {
                if attempt > 0 { ChatSessionLog.note("accepted after waiting") }
                return nil
            }
            ChatLog.note("Session refused directly after sign-in, code", code: code)
            ChatSessionLog.noteRefusal("refused directly after sign-in code=\(code) check=\(attempt + 1)")
            refused = code
        }
        return refused
    }

    private func request<T: Decodable>(_ request: URLRequest, using network: URLSession) async throws -> T {
        try Task.checkCancellation()
        let data: Data; let response: URLResponse
        let started = Date()
        do { (data, response) = try await network.data(for: request) }
        catch {
            ChatLog.answer(request, error: error, after: Date().timeIntervalSince(started))
            throw ChatSignInError.connection
        }
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else {
            ChatLog.answer(request, error: ChatAPIError.http(status ?? -1), after: Date().timeIntervalSince(started))
            throw ChatSignInError.response
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch {
            ChatLog.answer(request, error: error, after: Date().timeIntervalSince(started))
            throw ChatSignInError.response
        }
    }
}

/// Optional, explicit "Keep me signed in" persistence. Passwords and OTPs are never stored.
enum ChatAccountKeychain {
    static func serviceName(for bundleID: String?) -> String {
        let base = "com.costwisegroup.synology-chat-native.session"
        switch bundleID {
        case "com.costwisegroup.synology-chat-native.api": return base // Preserve existing normal-app sessions.
        case "com.costwisegroup.synology-chat-native.api-preview": return base + ".preview"
        case "com.costwisegroup.synology-chat-native": return base + ".wrapper-preview"
        default: return base + ".development"
        }
    }
    private static let service = serviceName(for: Bundle.main.bundleIdentifier)
    // Security.framework may wait for a protected macOS authorization dialog.
    // Keep that wait off the UI thread and serialize reads, writes and removals.
    private static let queue = DispatchQueue(label: "com.costwisegroup.synology-chat-native.keychain")

    private static func perform<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try operation() }) }
        }
    }

    static func loadAsync() async throws -> ChatAccount? { try await perform { try load() } }
    static func saveAsync(_ account: ChatAccount) async throws { try await perform { try save(account) } }
    static func removeAsync() async throws { try await perform { try remove() } }
    static func removeAsync(ifMatching account: ChatAccount) async throws {
        try await perform { try remove(ifMatching: account) }
    }
    private static let entries = ChatKeychainEntries(service: service), entry = "current"
    static func save(_ account: ChatAccount) throws { try entries.save(JSONEncoder().encode(account), as: entry) }
    static func load() throws -> ChatAccount? {
        try entries.load(entry).map { try JSONDecoder().decode(ChatAccount.self, from: $0) }
    }
    static func remove() throws { try entries.remove(entry) }

    static func remove(ifMatching account: ChatAccount) throws {
        guard let saved = try load(), matchesSession(saved, account) else { return }
        try remove()
    }

    static func matchesSession(_ saved: ChatAccount, _ account: ChatAccount) -> Bool {
        guard saved.session.sid == account.session.sid else { return false }
        if saved.session.baseURL == account.session.baseURL { return true }
        // QuickConnect can select a different trusted endpoint on each restore.
        guard let savedIdentity = saved.serverIdentity, !savedIdentity.isEmpty,
              savedIdentity == account.serverIdentity,
              let savedID = saved.connectionAddress, !savedID.isEmpty,
              let currentID = account.connectionAddress else { return false }
        return savedID.caseInsensitiveCompare(currentID) == .orderedSame
    }
}

/// Apply the user's current persistence choice before publishing the new sign-in.
/// An unchecked choice must not leave an older account queued for the next launch.
enum ChatSavedSignInPreference {
    static func apply(account: ChatAccount, remember: Bool,
                      save: (ChatAccount) async throws -> Void = { try await ChatAccountKeychain.saveAsync($0) },
                      remove: () async throws -> Void = { try await ChatAccountKeychain.removeAsync() }) async -> String? {
        do {
            if remember { try await save(account) }
            else { try await remove() }
            return nil
        } catch {
            return remember
                ? "Signed in, but the session could not be saved to Keychain. You may need to sign in again next time."
                : "Signed in, but your previous session could not be removed from Keychain. Choose “Forget last session” in the sign-in window, or it may open next time."
        }
    }
}
