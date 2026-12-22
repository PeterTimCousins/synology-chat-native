import Foundation
import SwiftUI

enum ChatMentions {
    static func attributed(_ token: String, names: [Int64: String], profileIDs: Set<Int64> = []) -> AttributedString {
        let label: String
        var destination: URL?
        if token.hasPrefix("@u:") {
            guard let id = Int64(token.dropFirst(3)), let name = names[id], !name.isEmpty else { return AttributedString(token) }
            label = "@" + name
            if profileIDs.contains(id) { destination = profileURL(id) }
        } else { label = token }
        var value = AttributedString(label)
        value.link = destination
        value.foregroundColor = NativeChatColors.accent
        value.backgroundColor = NativeChatColors.selected.opacity(0.65)
        return value
    }

    private static func profileURL(_ id: Int64) -> URL? {
        URL(string: "synology-chat-profile://user/\(id)")
    }

    static func userID(from destination: URL) -> Int64? {
        guard destination.scheme == "synology-chat-profile", let id = Int64(destination.lastPathComponent),
              id > 0, destination.absoluteString == profileURL(id)?.absoluteString else { return nil }
        return id
    }

    static func contains(_ id: Int64, in text: String) -> Bool {
        func containsMention(_ block: ChatMessageFormatting.Block) -> Bool {
            if let children = block.children { return children.contains(where: containsMention) }
            guard block.kind != .code else { return false }
            let source = block.text as NSString
            return ChatMessageFormatting.inlineFragments(in: block.text).contains { fragment in
                guard case .mention(let range) = fragment else { return false }
                let token = source.substring(with: range)
                return token.hasPrefix("@u:") && Int64(token.dropFirst(3)) == id
            }
        }
        return ChatMessageFormatting.blocks(text).contains(where: containsMention)
    }
}
