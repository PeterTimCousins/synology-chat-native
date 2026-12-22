import Foundation

/// The conversation to reopen at the next launch. Only its numeric ID is stored,
/// under the same opaque scope that separates accounts elsewhere.
struct NativeLastConversations {
    private static let key = "nativeLastConversations"
    let defaults: UserDefaults

    static var standard: NativeLastConversations { .init(defaults: .standard) }

    func channelID(scope: String) -> Int64? {
        guard let value = defaults.dictionary(forKey: Self.key)?[scope] as? NSNumber, value.int64Value > 0 else { return nil }
        return value.int64Value
    }

    func remember(_ channelID: Int64, scope: String) {
        guard channelID > 0, ChatNotificationAccountScope.isValid(scope), self.channelID(scope: scope) != channelID else { return }
        var values = defaults.dictionary(forKey: Self.key) ?? [:]
        values[scope] = NSNumber(value: channelID)
        defaults.set(values, forKey: Self.key)
    }
}

extension ChatChannel {
    /// Administrators can hide only the two built-in channels for everyone.
    var isGloballyHidden: Bool { (id == 1 || id == 2) && (hide_global_at ?? 0) > 0 }
}
