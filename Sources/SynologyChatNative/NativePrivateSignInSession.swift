import Foundation

/// Reuses the ordinary NAS session across preview rebuilds. It creates no
/// trusted-device credential and never relaxes the NAS verification-code policy.
enum NativePrivateSignInSession {
    struct Result {
        let account: ChatAccount
        var reused = false
        var warning: String?
    }
    private struct Envelope: Codable, CustomStringConvertible, CustomDebugStringConvertible {
        let version: Int
        let credentialFingerprint: String
        let account: ChatAccount
        var description: String { "[private preview session]" }
        var debugDescription: String { description }
    }
    static var location: URL { NativePrivateSignInFile.location.deletingLastPathComponent().appendingPathComponent("private-session.json") }
    static func signIn(_ credentials: NativePrivateSignInFile.Credentials, otp: String,
        file: URL = location,
        validate: (ChatAccount) async throws -> Void = { account in
            let api = try ChatAPIClient(session: account.session)
            try await api.discover()
            let users = try await api.users()
            guard users.filter({ $0.username?.caseInsensitiveCompare(account.username) == .orderedSame }).count == 1 else { throw ChatSignInError.response }
        }, authenticate: (NativePrivateSignInFile.Credentials, String) async throws -> ChatAccount = { try await $0.signIn(otp: $1) }) async throws -> Result {
        try Task.checkCancellation()
        if otp.isEmpty, var cached = try load(file, credentials: credentials) {
            do {
                try await validate(cached); try Task.checkCancellation()
                cached.sessionStorage = .privateFile(file)
                return .init(account: cached, reused: true)
            } catch let error as ChatAPIError where error.isExpiredSession {
                // Only a confirmed expired session needs a new login.
                try Task.checkCancellation()
            }
        }
        var account = try await authenticate(credentials, otp)
        try Task.checkCancellation()
        guard matches(account, credentials: credentials) else { throw ChatSignInError.response }
        account.sessionStorage = .privateFile(file)
        do {
            let data = try JSONEncoder().encode(Envelope(version: 1, credentialFingerprint: credentials.scopeFingerprint, account: account))
            try NativePrivateSignInFile.saveData(data, to: file)
            return .init(account: account)
        } catch is CancellationError { throw CancellationError() }
        catch {
            // A local save failure does not discard a successful NAS login.
            return .init(account: account, warning: "Signed in, but the private session could not be saved. A later rebuild may require sign-in again.")
        }
    }
    static func remove(ifMatching account: ChatAccount, from file: URL) async throws {
        try NativePrivateSignInFile.removeData(from: file) { data in
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            guard envelope.version == 1 else { throw NativePrivateSignInFile.Failure.invalid }
            let saved = envelope.account
            return !saved.importedFromOfficialApp && saved.username.utf8.elementsEqual(account.username.utf8)
                && saved.session.baseURL == account.session.baseURL && saved.session.sid == account.session.sid
                && saved.session.synoToken == account.session.synoToken
        }
    }

    private static func load(_ file: URL, credentials: NativePrivateSignInFile.Credentials) throws -> ChatAccount? {
        let data: Data
        do { data = try NativePrivateSignInFile.loadData(file, limit: 64 * 1024) }
        catch NativePrivateSignInFile.Failure.missing { return nil }
        // Unsafe ownership/permissions are errors, never an excuse to use a
        // token from a file another account can alter.
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.version == 1,
              envelope.credentialFingerprint == credentials.scopeFingerprint, matches(envelope.account, credentials: credentials) else { return nil }
        return envelope.account
    }
    private static func matches(_ account: ChatAccount, credentials: NativePrivateSignInFile.Credentials) -> Bool {
        guard !account.importedFromOfficialApp, account.username.utf8.elementsEqual(credentials.username.utf8),
              !account.session.sid.isEmpty, account.session.sid.utf8.count <= 8192,
              account.session.synoToken != "--------", account.session.synoToken.utf8.count <= 8192,
              account.session.tlsServerName == nil,
              let expected = URLComponents(string: credentials.server), let actual = URLComponents(url: account.session.baseURL, resolvingAgainstBaseURL: false) else { return false }
        return actual.scheme?.lowercased() == "https" && actual.host?.lowercased() == expected.host?.lowercased()
            && ((actual.port ?? 443) == (expected.port ?? 443) || (expected.port == nil && actual.port == ChatServerPortDiscovery.dsmPort)) && ["", "/"].contains(actual.path)
            && actual.user == nil && actual.password == nil && actual.query == nil && actual.fragment == nil
    }
}
