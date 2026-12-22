import Foundation

/// A web link someone chose to open from an archived message.
struct ChatArchiveLinkReview: Identifiable {
    let id = UUID()
    let archive: ChatArchive
    let post: ChatPost
    let destination: URL
    let accountGeneration: Int
    let archiveEpoch: Int
    let requiresConfirmation: Bool
    let flaggedByServer: Bool
}

/// Read-only parts of an archived message. An archive cannot change, so nothing here is interactive.
enum ChatArchivedMessage {
    static func stickerName(_ post: ChatPost, text: String) -> String? {
        guard post.type == "sticker" else { return nil }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(":"), text.hasSuffix(":"), text.count > 2 else { return nil }
        let name = String(text.dropFirst().dropLast())
        return ChatSticker.validName(name) ? name : nil
    }

    static func attachments(_ post: ChatPost) -> [ChatBotAttachment] {
        guard post.props?.encrypted != true, (post.delete_at ?? 0) == 0 else { return [] }
        return (post.props?.attachments ?? []).prefix(100).enumerated().compactMap {
            guard case .object = $0.element else { return nil }
            return .init(index: $0.offset, raw: $0.element)
        }
    }

    /// Every address that the archived message actually shows.
    static func destinations(_ post: ChatPost, text: String, cards: [ChatIndexedLinkPreview]) -> Set<URL> {
        guard post.type != "system", (post.delete_at ?? 0) == 0 else { return [] }
        var result = ChatMessageLinks.renderedDestinations(text)
        for attachment in attachments(post) { result.formUnion(ChatMessageLinks.renderedDestinations(attachment.text)) }
        for choice in ChatChannelPreviewContent.poll(post)?.choices ?? [] {
            result.formUnion(ChatMessageLinks.detectedWebLinks(in: choice.text).map(\.url))
        }
        result.formUnion(cards.compactMap { $0.preview.url.flatMap(ChatMessageLinks.webURL) })
        return result
    }
}
