import Foundation
import CryptoKit

enum ChatWebhookKind: String, Codable, CaseIterable, Identifiable {
    case incoming, outgoing, slash, chatbot
    var id: String { rawValue }
    var title: String {
        switch self { case .incoming: return "Incoming"; case .outgoing: return "Outgoing"; case .slash: return "Slash commands"; case .chatbot: return "Chatbots" }
    }
    /// One integration of this kind, for use inside a sentence.
    var noun: String {
        switch self { case .incoming: return "incoming webhook"; case .outgoing: return "outgoing webhook"; case .slash: return "slash command"; case .chatbot: return "chatbot" }
    }
    var api: String {
        switch self {
        case .incoming: return "SYNO.Chat.Webhook.Incoming"
        case .outgoing: return "SYNO.Chat.Webhook.Outgoing"
        case .slash: return "SYNO.Chat.Webhook.Slash"
        case .chatbot: return "SYNO.Chat.Chatbot"
        }
    }
    var usesChannel: Bool { self == .incoming || self == .outgoing }
    /// Chatbots accept messages at their own address; incoming webhooks post to one conversation.
    var externalMethod: String? {
        switch self { case .incoming: return "incoming"; case .chatbot: return "chatbot"; case .outgoing, .slash: return nil }
    }
}
/// The settings a slash command or chatbot adds to the shared bot record.
struct ChatWebhookProperties: Decodable, Equatable, CustomDebugStringConvertible {
    let command: String, summary: String, usage: String
    let purpose: String, welcomeNote: String, hidden: Bool
    fileprivate let callback: String?
    enum CodingKeys: String, CodingKey { case cmd, description, usage, url, purpose, welcome_note, hide_from_user }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        command = try c.decodeIfPresent(String.self, forKey: .cmd) ?? ""; summary = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        usage = try c.decodeIfPresent(String.self, forKey: .usage) ?? ""; purpose = try c.decodeIfPresent(String.self, forKey: .purpose) ?? ""
        welcomeNote = try c.decodeIfPresent(String.self, forKey: .welcome_note) ?? ""; hidden = try c.decodeIfPresent(Bool.self, forKey: .hide_from_user) ?? false
        callback = try c.decodeIfPresent(String.self, forKey: .url)
    }
    var debugDescription: String { "Integration properties [callback redacted]" }
}
struct ChatWebhookSecret: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    private let value: String
    init(_ value: String) { self.value = value }
    func reveal() -> String { value }
    var fingerprint: String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }
    var description: String { "[Webhook credential]" }
    var debugDescription: String { description }
}
struct ChatWebhookSummary: Decodable, Identifiable {
    let user_id: Int64
    let creator_id: Int64?
    let nickname: String
    let type: String?
    let bot_type: String?
    let channel_id: Int64?
    let is_disabled: Bool?
    let deleted: Bool?
    let delete_at: Double?
    let app_id: ChatJSON?
    let avatar_version: Int64?
    /// What the list says about an integration. Each part is only for show, so one that is missing or of another type
    /// is left out. The callback address may hold a secret and is not read here at all.
    let about: About
    struct About: Decodable {
        let createdAt: Date?, triggerWord: String?, command: String?, usage: String?, purpose: String?
        private enum CodingKeys: String, CodingKey { case create_at, trigger_word, slash_props, chatbot_props, cmd, usage, purpose }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let slash = try? c.nestedContainer(keyedBy: CodingKeys.self, forKey: .slash_props)
            let chatbot = try? c.nestedContainer(keyedBy: CodingKeys.self, forKey: .chatbot_props)
            // Milliseconds, up to the end of the year 9999.
            createdAt = (try? c.decode(Double.self, forKey: .create_at)).flatMap { $0 > 0 && $0 < 253_402_300_800_000 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
            triggerWord = try? c.decode(String.self, forKey: .trigger_word)
            command = try? slash?.decode(String.self, forKey: .cmd); usage = try? slash?.decode(String.self, forKey: .usage)
            purpose = try? chatbot?.decode(String.self, forKey: .purpose)
        }
    }
    private enum CodingKeys: String, CodingKey { case user_id, creator_id, nickname, type, bot_type, channel_id, is_disabled, deleted, delete_at, app_id, avatar_version }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user_id = try c.decode(Int64.self, forKey: .user_id); creator_id = try c.decodeIfPresent(Int64.self, forKey: .creator_id)
        nickname = try c.decode(String.self, forKey: .nickname); type = try c.decodeIfPresent(String.self, forKey: .type)
        bot_type = try c.decodeIfPresent(String.self, forKey: .bot_type); channel_id = try c.decodeIfPresent(Int64.self, forKey: .channel_id)
        is_disabled = try c.decodeIfPresent(Bool.self, forKey: .is_disabled); deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted)
        delete_at = try c.decodeIfPresent(Double.self, forKey: .delete_at); app_id = try c.decodeIfPresent(ChatJSON.self, forKey: .app_id)
        avatar_version = try c.decodeIfPresent(Int64.self, forKey: .avatar_version)
        about = try About(from: decoder)
    }
    var id: Int64 { user_id }
    var command: String? { kind == .slash ? about.command.flatMap { $0.isEmpty ? nil : $0 } : nil }
    var kind: ChatWebhookKind? { type == "bot" ? bot_type.flatMap(ChatWebhookKind.init(rawValue:)) : nil }
    var isDeleted: Bool { deleted == true || (delete_at ?? 0) > 0 }
    var appManaged: Bool {
        switch app_id { case nil, .null, .string(""), .integer(0), .bool(false): return false; default: return true }
    }
    func editable(by owner: Int64) -> Bool { id > 1 && creator_id == owner && kind != nil && !isDeleted && !appManaged }
}
struct ChatWebhookDetail: Decodable, CustomDebugStringConvertible {
    let user_id: Int64
    let creator_id: Int64?
    let bot_type: String?
    let nickname: String
    let is_disabled: Bool
    let channel_id: Int64
    let trigger_word: String?
    let properties: ChatWebhookProperties?
    private let credential: String?
    private let callback: String?
    enum CodingKeys: String, CodingKey { case user_id, creator_id, bot_type, nickname, is_disabled, channel_id, trigger_word, token, url, slash_props, chatbot_props }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user_id = try c.decode(Int64.self, forKey: .user_id); creator_id = try c.decodeIfPresent(Int64.self, forKey: .creator_id)
        bot_type = try c.decodeIfPresent(String.self, forKey: .bot_type); nickname = try c.decode(String.self, forKey: .nickname)
        is_disabled = try c.decode(Bool.self, forKey: .is_disabled)
        switch bot_type {
        case "slash": properties = try c.decode(ChatWebhookProperties.self, forKey: .slash_props); channel_id = 0
        case "chatbot": properties = try c.decode(ChatWebhookProperties.self, forKey: .chatbot_props); channel_id = 0
        default: properties = nil; channel_id = try c.decode(Int64.self, forKey: .channel_id)
        }
        trigger_word = try c.decodeIfPresent(String.self, forKey: .trigger_word)
        credential = try c.decodeIfPresent(String.self, forKey: .token); callback = try c.decodeIfPresent(String.self, forKey: .url) ?? properties?.callback
    }
    var token: ChatWebhookSecret? { credential.flatMap { $0.isEmpty ? nil : ChatWebhookSecret($0) } }
    var callbackURL: String { callback ?? "" }
    var debugDescription: String { "Webhook \(user_id) [credentials and callback redacted]" }
    func sameConfiguration(as other: Self, includeToken: Bool = true) -> Bool {
        user_id == other.user_id && creator_id == other.creator_id && bot_type == other.bot_type && nickname == other.nickname
        && is_disabled == other.is_disabled && channel_id == other.channel_id && (trigger_word ?? "") == (other.trigger_word ?? "")
        && callbackURL == other.callbackURL && properties == other.properties && (!includeToken || token == other.token)
    }
}
struct ChatWebhookDraft: Equatable, CustomDebugStringConvertible {
    var nickname = ""
    var enabled = false
    var channelID: Int64 = 0
    var triggerWord = ""
    var callbackURL = ""
    var command = "", summary = "", usage = ""
    var purpose = "", welcomeNote = "", hidden = false
    init() { }
    init(_ value: ChatWebhookDetail) {
        nickname = value.nickname; enabled = !value.is_disabled; channelID = value.channel_id; triggerWord = value.trigger_word ?? ""; callbackURL = value.callbackURL
        guard let more = value.properties else { return }
        command = more.command; summary = more.summary; usage = more.usage
        purpose = more.purpose; welcomeNote = more.welcomeNote; hidden = more.hidden
    }
    /// Everything `setWebhookDetails` writes; the name and enabled state are saved separately.
    mutating func takeDetails(from other: Self) {
        let name = nickname, wasEnabled = enabled
        self = other; nickname = name; enabled = wasEnabled
    }
    var normalized: Self {
        var v = self
        v.nickname = v.nickname.trimmingCharacters(in: .whitespacesAndNewlines); v.triggerWord = v.triggerWord.trimmingCharacters(in: .whitespacesAndNewlines)
        v.command = v.command.trimmingCharacters(in: .whitespacesAndNewlines); return v
    }
    var debugDescription: String { "Webhook draft [callback redacted]" }
    func matches(_ value: ChatWebhookDetail, kind: ChatWebhookKind) -> Bool {
        normalized.nickname == value.nickname && value.is_disabled == !enabled && detailsMatch(value, kind: kind)
    }
    func detailsMatch(_ value: ChatWebhookDetail, kind: ChatWebhookKind) -> Bool {
        let v = normalized, saved = ChatWebhookDraft(value)
        switch kind {
        case .incoming: return saved.channelID == v.channelID
        case .outgoing: return saved.channelID == v.channelID && saved.triggerWord == v.triggerWord && saved.callbackURL == v.callbackURL
        case .slash: return saved.command == v.command && saved.summary == v.summary && saved.usage == v.usage && saved.callbackURL == v.callbackURL
        case .chatbot: return saved.purpose == v.purpose && saved.welcomeNote == v.welcomeNote && saved.hidden == v.hidden && saved.callbackURL == v.callbackURL
        }
    }
    /// `commands` holds the names other slash commands on the server already use.
    func validate(kind: ChatWebhookKind, channels: [ChatChannel], commands: Set<String> = [], original: ChatWebhookDetail? = nil) throws {
        let v = normalized
        if let original, !v.enabled {
            var disabled = ChatWebhookDraft(original); disabled.enabled = false
            if v == disabled { return } // An invalid/unavailable old binding can always be disabled.
        }
        guard !v.nickname.isEmpty, v.nickname.utf16.count <= 32, !v.nickname.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw ChatTransferError(interfaceKey: "Use an integration name of 1–32 characters.") }
        switch kind {
        case .incoming, .outgoing:
            guard v.channelID == 0 && kind == .outgoing || channels.contains(where: { $0.id == v.channelID && $0.webhookEligible }) else { throw ChatTransferError(interfaceKey: "Choose an available, unencrypted conversation or channel.") }
            guard kind == .outgoing else { return }
            guard v.channelID != 0 || !v.triggerWord.isEmpty else { throw ChatTransferError(interfaceKey: "A trigger word is required for Any channel.") }
            try v.validateCallback()
        case .slash:
            guard ChatSlashSyntax.validName(v.command) else { throw ChatTransferError(interfaceKey: "Use only letters, numbers, hyphens and underscores in the command name.") }
            guard !commands.contains(v.command), !["help", "nickname", "myphoto"].contains(v.command) else { throw ChatTransferError(interfaceKey: "The command /%@ is already in use.", argument: v.command) }
            try v.validateCallback()
        case .chatbot:
            guard v.nickname.rangeOfCharacter(from: Self.chatbotNameExclusions) == nil else { throw ChatTransferError(interfaceKey: "A chatbot name cannot contain spaces or symbols such as @, # or /.") }
            guard v.purpose.utf16.count <= 128, v.welcomeNote.utf16.count <= 128 else { throw ChatTransferError(interfaceKey: "Keep the purpose and welcome message to 128 characters or fewer.") }
            guard !v.welcomeNote.isEmpty else { throw ChatTransferError(interfaceKey: "Enter a welcome message for this chatbot.") }
            if !v.callbackURL.isEmpty { try v.validateCallback() }
        }
    }
    /// The characters the official client refuses in channel and chatbot names.
    private static let chatbotNameExclusions = CharacterSet(charactersIn: "~!@{}<>`\\|?#$%^&*()+[]'\":;,/=").union(.whitespacesAndNewlines)
    private func validateCallback() throws {
        guard let url = URLComponents(string: callbackURL) ?? URLComponents(string: ChatMessageLinks.percentEncoded(callbackURL)), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              url.fragment == nil, !(url.queryItems ?? []).contains(where: { ["_sid", "synotoken"].contains($0.name.lowercased()) }) else { throw ChatTransferError(interfaceKey: "Use a complete HTTP or HTTPS callback URL without Synology session credentials or a fragment.") }
    }
}
extension ChatChannel { var webhookEligible: Bool { id > 0 && !encrypted && is_closed != true && (hide_global_at ?? 0) == 0 && (["public", "private", "anonymous", "synobot"].contains(type)) } }
struct ChatWebhookCatalogue {
    let entries: [ChatWebhookSummary]
    let channels: [ChatChannel]
    let ownerID: Int64
    let canCreate: Bool
    /// Every slash command on the server by integration ID, including those other accounts and apps own.
    let commands: [Int64: String]
    let accountGeneration: Int
    /// Every conversation the account can see, including those an integration cannot be pointed at.
    var knownChannels: [Int64: ChatChannel] = [:]
}
struct ChatWebhookSnapshot {
    let detail: ChatWebhookDetail
    let kind: ChatWebhookKind
    let catalogue: ChatWebhookCatalogue
    var photoVersion: Int64 { catalogue.entries.first { $0.id == detail.user_id }?.avatar_version ?? 0 }
    var otherCommands: Set<String> { Set(catalogue.commands.filter { $0.key != detail.user_id }.values) }
}
struct ChatWebhookFailure: LocalizedError {
    let uncertain: Bool
    let message: String
    /// What the server holds after a refusal that came when part of the change was already saved.
    var current: ChatWebhookSnapshot? = nil
    var errorDescription: String? { message }
    /// Explains the refusals the server gives a specific code for.
    static func refusal(_ error: Error) -> String? {
        guard case ChatAPIError.server(let code) = error else { return nil }
        switch code {
        case 700: return NativeLocalizedStrings.text("The server refused this command name because it is already in use.")
        case 702: return NativeLocalizedStrings.text("The server has reached its limit for integrations. Nothing was created.")
        case 704: return NativeLocalizedStrings.text("The server refused this name because another chatbot already uses it.")
        default: return nil
        }
    }
}
extension ChatAPIClient {
    func webhookSummaries() async throws -> [ChatWebhookSummary] {
        struct Response: Decodable { let users: [ChatWebhookSummary] }
        let value: Response = try await perform(requestForCall(api: "SYNO.Chat.User", method: "list", version: 2))
        guard Set(value.users.map(\.id)).count == value.users.count else { throw ChatAPIError.invalidResponse }
        return value.users.filter { $0.kind != nil }
    }
    func webhookDetail(kind: ChatWebhookKind, id: Int64) async throws -> ChatWebhookDetail {
        guard id > 1 else { throw ChatAPIError.invalidResponse }
        return try await perform(requestForCall(api: kind.api, method: "get", version: 1, parameters: ["user_id": .integer(id)]))
    }
    func createWebhook(kind: ChatWebhookKind) async throws -> Int64 {
        struct Created: Decodable { let user_id: Int64 }
        let value: Created = try await perform(requestForCall(api: kind.api, method: "create", version: 1))
        guard value.user_id > 1 else { throw ChatAPIError.invalidResponse }; return value.user_id
    }
}
