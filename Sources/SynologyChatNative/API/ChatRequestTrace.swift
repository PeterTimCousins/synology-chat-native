import Foundation

/// Tells a request that never left this Mac from one whose answer was lost. Both are reported
/// as `ChatAPIError.connection`, but only the lost one may have changed something on the server.
/// Requests that do not go through `ChatAPIClient.performEnvelope` count as possibly sent, unless they note it themselves.
final class ChatRequestTrace: @unchecked Sendable {
    @TaskLocal static var current: ChatRequestTrace?
    private let lock = NSLock()
    private var unsent = false, sent = false

    /// The last request could not be handed to the server, and no earlier one was.
    var neverSent: Bool { lock.lock(); defer { lock.unlock() }; return unsent && !sent }
    /// Reads made before the request that changes something do not count.
    func restart() { lock.lock(); defer { lock.unlock() }; unsent = false; sent = false }
    func note(sent wasSent: Bool) {
        lock.lock(); defer { lock.unlock() }
        if wasSent { sent = true } else { unsent = true }
    }

    /// Follows one request. Redirects and certificate checks stay with the session's own delegate.
    final class Probe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            lock.lock(); defer { lock.unlock() }
            // The system may repeat a request on a new connection, so an earlier try counts too.
            started = metrics.transactionMetrics.contains { $0.requestStartDate != nil }
        }
        func mayHaveSent(_ error: Error) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !started, let code = (error as? URLError)?.code else { return true }
            return !Self.beforeSending.contains(code)
        }
        /// Failures while looking up, reaching or trusting the server. A timeout is not one of them.
        private static let beforeSending: Set<URLError.Code> = [
            .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .dataNotAllowed,
            .internationalRoamingOff, .callIsActive, .secureConnectionFailed, .serverCertificateHasBadDate,
            .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
            .appTransportSecurityRequiresSecureConnection
        ]
    }
}
