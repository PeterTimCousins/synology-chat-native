import Foundation

/// Administrator choices that change what a person can do or see. A missing or
/// malformed value stays nil, meaning unknown; it never hides an existing option.
struct ChatServerPolicy: Decodable, Equatable {
    /// The mode behind "Server default" notifications: all, mention, mention_subscribe or none.
    let notifyType: String?
    let allowEncryption: Bool?
    /// Notifications name the sender by nickname when true, otherwise by username.
    let notificationUsesNickname: Bool?
    let allowCustomJitsi: Bool?
    let allowGuest: Bool?

    static let unknown = ChatServerPolicy()
    var encryptionDisabled: Bool { allowEncryption == false }

    init(notifyType: String? = nil, allowEncryption: Bool? = nil, notificationUsesNickname: Bool? = nil,
         allowCustomJitsi: Bool? = nil, allowGuest: Bool? = nil) {
        self.notifyType = notifyType.flatMap { ["all", "mention", "mention_subscribe", "none"].contains($0) ? $0 : nil }
        self.allowEncryption = allowEncryption
        self.notificationUsesNickname = notificationUsesNickname
        self.allowCustomJitsi = allowCustomJitsi
        self.allowGuest = allowGuest
    }

    /// The live setting event replaces the whole administrator record.
    init(_ record: ChatJSON) {
        func flag(_ key: String) -> Bool? { if case .bool(let value)? = record[key] { return value }; return nil }
        self.init(notifyType: record["notify_type"]?.string, allowEncryption: flag("allow_encryption"),
                  notificationUsesNickname: flag("notification_render_nickname"),
                  allowCustomJitsi: flag("allow_custom_jitsi"), allowGuest: flag("allow_guest"))
    }

    init(from decoder: Decoder) throws { self.init(try ChatJSON(from: decoder)) }
}
