import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The wording of a desktop notification. The title carries the conversation,
/// so the body has to say who did what.
struct ChatNotificationText {
    static let maximumLength = 500
    let post: ChatPost
    /// nil when the sender is unknown or the title already names them.
    let sender: String?
    let preview: Bool
    let encrypted: Bool
    let reminder: Bool
    let mentionNames: [Int64: String]
    /// Readable text for a system post; nil for every other type.
    let systemText: String?
    var language = NativeInterfaceLanguageRuntime.current
    var bundle: Bundle? = nil

    var body: String {
        // Joins, pins and similar notices are not message content, so they are
        // shown even when previews are off.
        if post.type == "system", let systemText, !systemText.isEmpty { return String(systemText.prefix(Self.maximumLength)) }
        if reminder && !preview { return text("Message reminder") }
        if preview && encrypted {
            let summary = text(post.isReply ? "Encrypted reply" : "Encrypted message")
            return sender.map { objects("%@: %@", $0, summary) } ?? summary
        }
        switch post.type {
        case "normal":
            let message = preview ? content : ""
            if !message.isEmpty { return sender.map { objects("%@: %@", $0, message) } ?? message }
            return unspecified
        case "file":
            let name = post.file_props?.name.map { String($0.prefix(160)) } ?? ""
            let detail = [name, content].filter { !$0.isEmpty }.joined(separator: " · ")
            return summary(detail, known: "%@ shared a file: %@", knownPlain: "%@ shared a file",
                           unnamed: "Shared a file: %@", unnamedPlain: "Shared a file")
        case "sticker":
            return summary("", known: "", knownPlain: "%@ sent a sticker", unnamed: "", unnamedPlain: "Sent a sticker")
        case "vote":
            return summary(content, known: "%@ created a poll: %@", knownPlain: "%@ created a poll",
                           unnamed: "Created a poll: %@", unnamedPlain: "Created a poll")
        default:
            return preview ? text("New activity") : unspecified
        }
    }

    private var unspecified: String {
        guard let sender else { return text(post.isReply ? "New reply" : "New message") }
        return object(post.isReply ? "%@ replied in a thread" : "%@ sent a message", sender)
    }
    private var content: String {
        String(Self.readable(post.message, names: mentionNames).trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maximumLength))
    }
    private func summary(_ detail: String, known: String, knownPlain: String, unnamed: String, unnamedPlain: String) -> String {
        let shown = preview ? detail : ""
        if let sender { return shown.isEmpty ? object(knownPlain, sender) : objects(known, sender, shown) }
        guard preview else { return unspecified }
        return shown.isEmpty ? text(unnamedPlain) : object(unnamed, shown)
    }
    private func text(_ key: String) -> String {
        NativeLocalizedStrings.text(key, language: language, bundle: bundle ?? NativeLocalizedStrings.resourceBundle)
    }
    private func object(_ key: String, _ value: String) -> String {
        NativeLocalizedStrings.object(key, value, language: language, bundle: bundle ?? NativeLocalizedStrings.resourceBundle)
    }
    private func objects(_ key: String, _ first: String, _ second: String) -> String {
        NativeLocalizedStrings.objects(key, first, second, language: language, bundle: bundle ?? NativeLocalizedStrings.resourceBundle)
    }

    private static let tokens = try! NSRegularExpression(pattern: #"<pre[\s\S]*?</pre>|@u:(\d+)"#)
    /// Replaces @u:ID with the name the timeline shows. Code blocks and unknown
    /// people keep the original text.
    static func readable(_ message: String, names: [Int64: String]) -> String {
        // The same plain text as elsewhere: emoji as emoji, links by their label and no style marks.
        if !message.contains("<pre") { return ChatMessageFormatting.plainText(message.replacingOccurrences(of: " &nbsp;", with: "  "), mentions: names) }
        let source = message.replacingOccurrences(of: " &nbsp;", with: "  ") as NSString
        var result = "", position = 0
        for match in tokens.matches(in: source as String, range: NSRange(location: 0, length: source.length)) {
            let id = match.range(at: 1)
            guard id.location != NSNotFound, let user = Int64(source.substring(with: id)),
                  let name = names[user], !name.isEmpty else { continue }
            result += source.substring(with: NSRange(location: position, length: match.range.location - position)) + "@" + name
            position = NSMaxRange(match.range)
        }
        return result + source.substring(from: position)
    }
}

extension NativeChatPreviewModel {
    /// Administrators choose whether notifications use nicknames. Until that is
    /// known, use the same name as the rest of the app.
    func notificationSender(_ post: ChatPost) -> String? {
        let person = directory.first { $0.user_id == post.creator_id }
        if serverPolicy.notificationUsesNickname == false, let username = person?.username, !username.isEmpty { return username }
        return names[post.creator_id].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// True when the conversation title is this person's own name.
    /// Without its members, a conversation has only a number. The sender names a direct one; a group must not look private.
    func notificationTitle(_ channel: ChatChannel?, sender: Int64?) -> (text: String, namesSender: Bool) {
        guard let channel else { return ("Synology Chat", false) }
        guard channel.type == "anonymous", channel.defaultTitle == nil, channelMemberIDs[channel.id] == nil else { return (title(channel), false) }
        guard (channel.total_member_count ?? 2) == 2 else { return (NativeLocalizedStrings.text("Group conversation"), false) }
        guard let name = sender.flatMap({ names[$0] }) else { return ("Synology Chat", false) }
        return (name, true)
    }

    func notificationTitleNames(_ sender: Int64, in channel: ChatChannel?) -> Bool {
        guard let channel, channel.name.isEmpty else { return false }
        if channel.type == "chatbot" { return channel.creator_id == sender }
        guard channel.type == "anonymous", let members = channelMemberIDs[channel.id] else { return false }
        return members.count == 2 && members.contains(sender)
    }

    /// A deletion notice can quote the deleted message. Leave the quote out when
    /// previews are off or the conversation it came from is encrypted.
    func notificationSystemText(_ post: ChatPost, preview: Bool) -> String? {
        guard post.type == "system" else { return nil }
        return post.systemEventText(names: names, viewerID: userID, readDeletedContent: { [self] content in
            let source = channels.first { $0.id == content.channelID ?? post.channel_id }
            return preview && !content.encrypted && source?.encrypted == false ? (content.isFile ? content.text : ChatMentions.named(content.text, names: mentionNames)) : nil
        }, replyAuthorID: post.system_props?.value["trigger_user_id"]?.integer)
    }
}

/// A picture beside an image notification. It is optional: a slow or unusual
/// thumbnail must never hold back the notification itself.
enum NativeNotificationImage {
    static let maximumWait: TimeInterval = 3

    static func load<Value: Sendable>(wait: TimeInterval = maximumWait, _ read: @escaping @Sendable () async throws -> Value) async -> Value? {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask { try? await read() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    static func fileExtension(_ data: Data) -> String? {
        guard data.count <= 10 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0, let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), [UTType.jpeg, .png, .gif].contains(type) else { return nil }
        return type.preferredFilenameExtension
    }

    /// macOS moves an accepted attachment into its own store. The caller removes
    /// the folder afterwards, which also covers a rejected notification.
    static func write(_ data: Data) -> URL? {
        guard let suffix = fileExtension(data) else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat-notification-" + UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent("image." + suffix)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .withoutOverwriting)
            return file
        } catch { try? FileManager.default.removeItem(at: folder); return nil }
    }
}
