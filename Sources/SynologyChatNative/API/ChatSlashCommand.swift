import Foundation
import CryptoKit

struct ChatSlashProperties: Decodable, Equatable {
    let cmd: String?
    let description: String?
    let usage: String?
    let endpointFingerprint: String?
    enum CodingKeys: String, CodingKey { case cmd, description, usage, url }
    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        cmd = try? c?.decode(String.self, forKey: .cmd)
        description = try? c?.decode(String.self, forKey: .description)
        usage = try? c?.decode(String.self, forKey: .usage)
        let endpoint = try? c?.decode(String.self, forKey: .url)
        endpointFingerprint = endpoint.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
    }
}
struct ChatSlashCommand: Equatable, Identifiable {
    enum Kind: Equatable { case help, nickname, photo, server(Int64) }
    let name: String
    let description: String
    let usage: String
    let kind: Kind
    let endpointFingerprint: String?
    var id: String { name }
    var isIntegration: Bool {
        if case .server = kind { return true }
        return false
    }
    static let suggestionGroupLimit = 100
    struct Suggestion {
        let command: ChatSlashCommand
        let hasMoreInGroup: Bool
    }

    static func suggestions(in catalogue: [Self], query: String) -> [Suggestion] {
        let matcher = ChatSearchMatch(query: query)
        let ranked = catalogue.compactMap { command -> (command: Self, score: Double)? in
            let score = matcher.score(command.name)
            return score == 0 ? nil : (command, score)
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.command.name < $1.command.name
        }.map(\.command)
        func visible(_ group: [Self]) -> [Suggestion] {
            let truncated = group.count > suggestionGroupLimit
            return group.prefix(suggestionGroupLimit).enumerated().map { index, command in
                Suggestion(command: command, hasMoreInGroup: truncated && index == suggestionGroupLimit - 1)
            }
        }
        return visible(ranked.filter { !$0.isIntegration }) + visible(ranked.filter(\.isIntegration))
    }

    /// Built-in commands send translation keys instead of text. A key must never reach the screen.
    private static func serverText(_ value: String?) -> String? {
        switch value {
        case "webhook_builtin:desc_conference_jitsi": return "Start a Jitsi video meeting"
        case "webhook_builtin:desc_conference_appearin": return "Start an Appear.in video meeting"
        case "webhook_builtin:desc_conference_jumpchat": return "Start a JumpChat video meeting"
        case let value?: return value.isEmpty || value.hasPrefix("webhook_builtin:") ? nil : value
        case nil: return nil
        }
    }
    /// What to type after the name, for rows that already show the name.
    var argumentHint: String? {
        let command = "/" + name
        let hint = usage == command ? "" : usage.hasPrefix(command + " ") ? String(usage.dropFirst(command.count + 1)) : usage
        return hint.isEmpty ? nil : hint
    }

    static func catalogue(users: [ChatUser], encrypted: Bool, customJitsi: Bool = false) throws -> [Self] {
        guard Set(users.map(\.user_id)).count == users.count else { throw ChatAPIError.invalidResponse }
        let builtIn = [Self(name: "help", description: "Open Chat Help", usage: "/help", kind: .help, endpointFingerprint: nil),
                       Self(name: "nickname", description: "Edit your display name", usage: "/nickname Your display name", kind: .nickname, endpointFingerprint: nil),
                       Self(name: "myphoto", description: "Change your profile photo", usage: "/myphoto", kind: .photo, endpointFingerprint: nil)]
        // As in the official client, the first command with a name wins and the server's come first.
        var result: [Self] = []
        for user in users where user.type == "bot" && user.bot_type == "slash" && user.isAvailable && user.user_id > 0 {
            guard let props = user.slash_props, let name = props.cmd, ChatSlashSyntax.validName(name), !(encrypted && name == "jitsi") else { continue }
            guard !result.contains(where: { $0.name == name }) else { continue }
            let description = serverText(props.description) ?? "Configured integration command"
            // With its own meeting servers, an administrator lets people choose one by number.
            let usage = customJitsi && name == "jitsi" ? "/jitsi -s [1-5] [conference title]" : serverText(props.usage) ?? "/" + name
            result.append(.init(name: name, description: description, usage: usage, kind: .server(user.user_id), endpointFingerprint: props.endpointFingerprint))
        }
        result += builtIn.filter { command in !result.contains { $0.name == command.name } }
        return result.sorted { $0.name < $1.name }
    }
}
enum ChatSlashSyntax {
    static func validName(_ text: String) -> Bool { !text.isEmpty && text.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil }
    static func name(_ text: String) -> String? {
        guard let range = text.range(of: #"^/[A-Za-z0-9_-]+"#, options: .regularExpression) else { return nil }
        return String(text[range].dropFirst())
    }
    /// The name must be the whole first word to act at once: "/help/index.html" may be a file path.
    static func isComplete(_ text: String) -> Bool { text.range(of: #"^/[A-Za-z0-9_-]+(?!\S)"#, options: .regularExpression) != nil }
    /// A complete name and nothing else, for commands that would drop any other text.
    static func isBare(_ text: String) -> Bool { isComplete(text) && arguments(text).isEmpty }
    static func completionTrigger(text: String, selection: NSRange) -> ChatMentionCompletion.Trigger? {
        guard text.first == "/", selection.length == 0, selection.location >= 1 else { return nil }
        let token = text.prefix { !$0.isWhitespace }
        let name = token.dropFirst()
        guard selection.location <= token.utf16.count, name.isEmpty || validName(String(name)) else { return nil }
        // Command names are ASCII, so the native field's UTF-16 caret is also a character offset.
        return .init(range: NSRange(location: 0, length: token.utf16.count),
                     query: String(name.prefix(selection.location - 1)), marker: "/")
    }
    static func insert(_ command: ChatSlashCommand, trigger: ChatMentionCompletion.Trigger,
                       text: String, selection: NSRange, known: [String] = []) -> ChatComposerEdit.Result? {
        guard completionTrigger(text: text, selection: selection) == trigger else { return nil }
        // A word that was already there stays when a command is typed in front of it.
        let range = ChatMentionCompletion.replacement(for: trigger, text: text, selection: selection) { word in
            known.contains { $0.caseInsensitiveCompare(word) == .orderedSame } || command.name.lowercased().hasPrefix(word.lowercased())
        }
        return ChatComposerEdit.insert("/" + command.name, into: text, selection: range, separated: true)
    }
    static func arguments(_ text: String) -> String {
        guard let name = name(text) else { return "" }
        return String(text.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// The new display name when it can go straight to the profile editor.
    static func nickname(_ text: String) -> String? {
        let value = arguments(text)
        return value.isEmpty || value.utf16.count > 255 ? nil : value
    }
    static func completing(_ text: String, with command: String) -> String {
        guard validName(command), text.hasPrefix("/") else { return text }
        let count = (name(text)?.count ?? 0) + 1
        let suffix = String(text.dropFirst(count))
        return "/" + command + (suffix.isEmpty ? " " : suffix)
    }
    static func invocationKey(channelID: Int64, command: ChatSlashCommand, message: String) -> String {
        let kind:String
        switch command.kind {
        case .help:kind = "help"
        case .nickname:kind = "nickname"
        case .photo:kind = "myphoto"
        case .server(let userID):kind = "server:\(userID)"
        }
        let value = "v1|\(channelID)|\(kind)|" + message
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
struct NativeSlashCommandRequest: Identifiable {
    let id = UUID()
    let channel: ChatChannel
    let rootID: Int64?
    let memberIDs: Set<Int64>
    let commands: [ChatSlashCommand]
    let initialText: String
    let originText: String?
    let accountGeneration: Int
    /// Opened at once when the text needs nothing more from the command window.
    enum Editor: Equatable { case nickname(String), photo }
    var editor: Editor? = nil
}
struct ChatSlashResult: Decodable {
    let message: String?
    var displayMessage: String {
        guard let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Command sent. The integration may update the conversation separately." }
        return message
    }
}
struct ChatSlashFailure: LocalizedError {
    let uncertain: Bool
    let message: String
    var errorDescription: String? { message }
}
extension ChatAPIClient {
    func executeSlashCommand(channelID: Int64, userID: Int64, message: String) async throws -> ChatSlashResult {
        guard channelID > 0, userID > 0, ChatSlashSyntax.name(message) != nil, ChatMessageText.isAllowed(message) else { throw ChatAPIError.invalidResponse }
        return try await perform(requestForCall(api: "SYNO.Chat.Webhook.Slash", method: "execute", version: 2,
            parameters: ["channel_id": .integer(channelID), "user_id": .integer(userID), "message": .string(message)]))
    }
}
