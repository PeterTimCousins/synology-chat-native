import Foundation

extension ChatAPIError {
    /// The server answered that it did not carry out the request. Code 117 is its
    /// generic failure and can follow a stored message, so that stays unconfirmed,
    /// as does a failure without a code (-1).
    var isDefiniteRefusal: Bool {
        if case .server(let code) = self { return code > 0 && code != 117 }
        if case .package = self { return true }
        return false
    }

    var draftKeptMessage: String { NativeLocalizedStrings.object("%@ Your draft is kept.", message()) }
}
