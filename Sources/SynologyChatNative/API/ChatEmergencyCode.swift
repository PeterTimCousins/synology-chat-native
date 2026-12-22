import Foundation

/// What a server's request for a verification code makes possible.
struct ChatSignInCodeStep {
    /// Nil when the server does not offer to email a code.
    let emergencyCode: ChatEmergencyCodeRoute?
    /// This Mac was trusted before, but the server asked for a code anyway.
    let wasTrusted: Bool
}

/// The server that asked for the code, so an emergency code comes from the same one.
struct ChatEmergencyCodeRoute {
    let server: ChatResolvedServer
    let endpoint: ChatAPIEndpoint
    /// As typed. The server looks up its own account, without Chat's guest prefix.
    let username: String
}

enum ChatEmergencyCodeError: LocalizedError {
    case rejected
    /// The server may have sent the email before the reply was lost.
    case unconfirmed
    var errorDescription: String? {
        switch self {
        case .rejected: return NativeLocalizedStrings.text("The server could not email a code. Your account may have no email address. Contact your administrator.")
        case .unconfirmed: return NativeLocalizedStrings.text("Could not confirm that a code was sent. Check your email before sending another.")
        }
    }
}

extension ChatAuthentication {
    static let emergencyCodeAPI = "SYNO.Core.OTP.Mail"

    static func emergencyCodeRoute(server: ChatResolvedServer, endpoint: ChatAPIEndpoint?, username: String) -> ChatEmergencyCodeRoute? {
        guard let endpoint, endpoint.minVersion <= 1, endpoint.maxVersion >= 1, isSafePath(endpoint.path) else { return nil }
        return .init(server: server, endpoint: endpoint, username: username)
    }

    /// Emails a code to the account's own address. Only ever called for a confirmed
    /// click, and never retried here.
    func sendEmergencyCode(_ route: ChatEmergencyCodeRoute) async throws {
        struct Reply: Decodable { let success: Bool }
        try Task.checkCancellation()
        let api = Self.emergencyCodeAPI
        var username = route.username
        if route.endpoint.requestFormat == "JSON" {
            username = String(decoding: try JSONEncoder().encode(username), as: UTF8.self)
        }
        var request = URLRequest(url: route.server.baseURL.appendingPathComponent("webapi/" + route.endpoint.path + "/" + api))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = ChatAPIClient.formEncode(["api": api, "method": "send", "version": "1", "username": username]).data(using: .utf8)
        let reply: Reply
        do {
            let (data, response) = try await withNetwork(for: route.server) { try await $0.data(for: request) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ChatEmergencyCodeError.unconfirmed }
            reply = try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            try Task.checkCancellation()
            throw ChatEmergencyCodeError.unconfirmed
        }
        guard reply.success else { throw ChatEmergencyCodeError.rejected }
    }
}
