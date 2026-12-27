import Foundation

/// The pattern for every action that saves a record before its one request:
///  1. Save the record, publish it, then send the request through `dispatching`.
///  2. `dispatched == false` in the catch means that nothing changed: the server refused, or the request
///     never left this Mac. Remove the record (`removeUndispatched`) and throw the error as it is.
///  3. `dispatched == true` means that the answer was lost. The record stays, also after a restart, and blocks
///     a repeat. The person can check it, and an `acknowledge…` function clears it when the check settles nothing.
///  4. A published record is also there while the request runs. A window shows progress for its own request, and
///     the "earlier attempt" warning only when that is not running.
extension NativeChatPreviewModel {
    /// Sends the one request that changes something. `dispatched` stays true while its outcome is unknown.
    /// A clear refusal, or a request that never left, means that nothing changed: the person gets the reason and can try again.
    static func dispatching<Value>(_ dispatched: inout Bool, _ request: @MainActor () async throws -> Value) async throws -> Value {
        dispatched = true
        let trace = ChatRequestTrace()
        do { return try await ChatRequestTrace.$current.withValue(trace) { try await request() } }
        catch let refusal as ChatAPIError where refusal.isDefiniteRefusal && !refusal.integrationMayHaveActed {
            dispatched = false
            throw refusal
        } catch where trace.neverSent {
            dispatched = false
            throw ChatAPIError.connection
        }
    }

    static func refusalMessage(_ error: Error) -> String? {
        (error as? ChatAPIError).flatMap { $0.isDefiniteRefusal ? $0.message() : nil }
    }
}

extension ChatAPIError {
    /// The server passed the request on, but the integration did not answer in time. It may still act on it.
    var integrationMayHaveActed: Bool { if case .server(701) = self { return true }; return false }
}
