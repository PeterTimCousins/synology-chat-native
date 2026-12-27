import Foundation

/// Names and members that signing in already knows without another request.
/// Missing membership stays unknown rather than becoming an authoritative empty set.
@MainActor
enum NativeConversationBootstrap {
    struct Result {
        var titles: [Int64: String] = [:]
        var memberIDs: [Int64: [Int64]] = [:]
        /// Direct conversations whose members must be read one by one, the most visible first.
        var unresolved: [Int64] = []
    }

    static func resolve(channels: [ChatChannel], names: [Int64: String], currentUserID: Int64?) -> Result {
        var result = Result()
        var unresolved: [ChatChannel] = []
        for channel in channels where channel.defaultTitle == nil {
            if channel.type == "chatbot", let id = channel.creator_id, let name = names[id] {
                result.titles[channel.id] = name
            } else if let ids = channel.listedMembers(including: currentUserID) {
                result.memberIDs[channel.id] = ids
            }
        }
        for channel in channels where channel.type == "anonymous" && result.memberIDs[channel.id] == nil { unresolved.append(channel) }
        result.unresolved = readingOrder(unresolved)
        return result
    }

    /// Unread conversations and then the most recent ones are the rows on screen.
    static func readingOrder(_ channels: [ChatChannel]) -> [Int64] {
        channels.sorted { a, b in
            if (a.sidebarUnreadCount > 0) != (b.sidebarUnreadCount > 0) { return a.sidebarUnreadCount > 0 }
            let left = a.channel_order_time ?? 0, right = b.channel_order_time ?? 0
            return left == right ? a.id < b.id : left > right
        }.map(\.id)
    }

    /// Session, cancellation, server incompatibility and secure transport errors
    /// must remain visible instead of being labelled a missing name.
    static func canDeferMemberFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let error = error as? ChatAPIError {
            switch error {
            case .invalidServer, .unsupportedAPI, .chatNotInstalled, .package, .packageMissing: return false
            case .server(105): return false
            case .server: return !error.isExpiredSession
            case .http(let status): return ![401, 403].contains(status)
            case .connection: return false // The API erases underlying TLS and cancellation details.
            case .invalidResponse: return true
            }
        }
        let value = error as NSError
        if value.domain == NSURLErrorDomain {
            let fatalCodes: Set<Int> = [
                URLError.cancelled.rawValue,
                URLError.appTransportSecurityRequiresSecureConnection.rawValue,
                URLError.secureConnectionFailed.rawValue,
                URLError.serverCertificateHasBadDate.rawValue,
                URLError.serverCertificateUntrusted.rawValue,
                URLError.serverCertificateHasUnknownRoot.rawValue,
                URLError.serverCertificateNotYetValid.rawValue,
                URLError.clientCertificateRejected.rawValue,
                URLError.clientCertificateRequired.rawValue,
                URLError.userAuthenticationRequired.rawValue
            ]
            return !fatalCodes.contains(value.code)
        }
        // Decode errors and isolated channel-policy failures can be retried by
        // reconnecting; their absent member entry cannot authorize an action.
        return true
    }
}
