import Foundation

enum ChatMessageText {
    // The official JavaScript client measures this limit in UTF-16 code units.
    static let maximumLength = 2_000
    static func isAllowed(_ text: String) -> Bool { text.utf16.count <= maximumLength }
    /// The official client trims a message as it is sent, after checking its length.
    /// A leading code block begins with its fence, so its own indentation is kept.
    static func outgoing(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    static func warning(for text: String) -> String? {
        guard !isAllowed(text) else { return nil }
        return "Message is too long (\(text.utf16.count.formatted())/2,000 characters). Shorten it to continue."
    }
}
