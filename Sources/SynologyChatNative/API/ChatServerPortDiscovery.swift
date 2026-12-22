import Foundation

/// DSM answers on 443 or on its own HTTPS port, 5001. When no port was typed, ask
/// both who they are. The question carries no account details, and the usual
/// certificate checks apply to each answer.
enum ChatServerPortDiscovery {
    static let dsmPort = 5001
    private enum Answer { case dsm, other, untrusted, none }
    private enum Event { case primary(Answer), alternate(Answer), waited }

    /// Port 443 wins if both answer, so that an address always leads to the same
    /// server entry; `grace` limits how long a silent 443 can hold up 5001.
    static func resolve(_ base: URL, network: URLSession, grace: Duration = .seconds(3)) async throws -> URL {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false), parts.port == nil else { return base }
        parts.port = dsmPort
        guard let alternate = parts.url else { throw ChatSignInError.invalidAddress }
        let result = await withTaskGroup(of: Event.self, returning: Result<URL, ChatSignInError>.self) { group in
            group.addTask { .primary(await ask(base, network: network)) }
            group.addTask { .alternate(await ask(alternate, network: network)) }
            var first: Answer?, second: Answer?
            for await event in group {
                switch event {
                case .primary(let answer): first = answer
                case .alternate(let answer):
                    second = answer
                    if answer == .dsm, first == nil {
                        group.addTask { try? await Task.sleep(for: grace); return .waited }
                    }
                case .waited: if first == nil { first = Answer.none }
                }
                if first == .dsm { group.cancelAll(); return .success(base) }
                if second == .dsm, first != nil { group.cancelAll(); return .success(alternate) }
                if first != nil, second != nil { break }
            }
            // A certificate problem is the more useful thing to report.
            if first == .untrusted || second == .untrusted { return .failure(.connection) }
            return .failure(first == .other || second == .other ? .serverNotFound : .connection)
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private static func ask(_ base: URL, network: URLSession) async -> Answer {
        struct Reply: Decodable { let success: Bool; let data: [String: ChatAPIEndpoint]? }
        var request = ChatAuthentication.infoRequest(base, query: "SYNO.API.Auth")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await network.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let reply = try? JSONDecoder().decode(Reply.self, from: data),
                  reply.success, reply.data?["SYNO.API.Auth"] != nil else { return .other }
            return .dsm
        } catch let error as URLError {
            switch error.code {
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .secureConnectionFailed: return .untrusted
            default: return .none
            }
        } catch { return .none }
    }
}
