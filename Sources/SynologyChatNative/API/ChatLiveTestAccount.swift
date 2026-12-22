#if DEBUG
import Foundation

/// The server and account that the developer's live checks may use. They come from the environment, never from
/// the source. Without them the checks stop before they send anything.
enum ChatLiveTestAccount {
    static let serverKey = "CHAT_NATIVE_TEST_SERVER"
    static let usernameKey = "CHAT_NATIVE_TEST_USERNAME"

    static func username(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        guard let name = environment[usernameKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            throw ChatAPIError.invalidResponse
        }
        return name
    }

    /// Needs the same HTTPS host and port as the configured address, such as "https://nas.example.com:5001".
    static func matches(_ url: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let text = environment[serverKey], let expected = URL(string: text), expected.scheme?.lowercased() == "https",
              url.scheme?.lowercased() == "https", let host = expected.host?.lowercased(), !host.isEmpty else { return false }
        return url.host?.lowercased() == host && (url.port ?? 443) == (expected.port ?? 443)
    }
}
#endif
