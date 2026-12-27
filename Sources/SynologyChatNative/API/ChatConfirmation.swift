import Foundation

/// The server accepted a change. What it lists can still be a moment behind, so one look that differs is no reason
/// for a warning. This only reads again; it never repeats the change.
@MainActor enum ChatConfirmation {
    static var delays: [TimeInterval] = [0, 0.5, 1.5]

    /// `read` reads the result and throws when it does not show the change yet. Without an accepted change it runs once.
    static func settled<Value>(after accepted: Bool = true, _ read: @MainActor () async throws -> Value) async throws -> Value {
        var remaining = (accepted ? delays : []).dropFirst()
        while true {
            do { return try await read() }
            catch {
                // A refusal, a sign-out or another account does not pass by waiting.
                guard !(error is CancellationError), (error as? ChatAPIError)?.isDefiniteRefusal != true, let delay = remaining.popFirst() else { throw error }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }
}
