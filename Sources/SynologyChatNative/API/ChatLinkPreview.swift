import Foundation

/// Server-supplied Open Graph metadata. Malformed optional metadata must not hide a message.
struct ChatLinkPreview: Decodable {
    let url: String?
    let title: String?
    let description: String?
    let image: String?
    let favicon: String?
    let image_prop: ChatPreviewImageDimensions?
    let reportedHidden: Bool?
    var hidden: Bool { reportedHidden != false }
    enum CodingKeys: String, CodingKey { case url, title, description, image, favicon, image_prop, hidden }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try? c.decode(String.self, forKey: .url)
        title = try? c.decode(String.self, forKey: .title)
        description = try? c.decode(String.self, forKey: .description)
        image = try? c.decode(String.self, forKey: .image)
        favicon = try? c.decode(String.self, forKey: .favicon)
        image_prop = try? c.decode(ChatPreviewImageDimensions.self, forKey: .image_prop)
        reportedHidden = c.contains(.hidden) ? try? c.decode(Bool.self, forKey: .hidden) : false
    }
}

/// Image dimensions supplied with NAS file attachments and Open Graph previews.
struct ChatPreviewImageDimensions: Decodable, Equatable {
    let width: Int
    let height: Int
    private enum CodingKeys: String, CodingKey { case width, height }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        guard width > 0, height > 0, width <= 16_000, height <= 16_000,
              width <= 32_000_000 / height else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid preview image dimensions"))
        }
    }
    var isSmall: Bool { width <= 64 && height <= 64 }
}

enum ChatLinkPreviewAsset: String {
    case image, favicon
    func url(in preview: ChatLinkPreview) -> String? {
        switch self { case .image: return preview.image; case .favicon: return preview.favicon }
    }
}

struct ChatPostProperties: Decodable {
    let safe_url: Bool?
    let encrypted: Bool?
    let vote:ChatPoll?
    let forward:ChatForwardOrigin?
    let remind_at:Double?
    let attachments: [ChatJSON]?
    enum CodingKeys: String, CodingKey { case safe_url, encrypted, vote, forward, remind_at, attachments }
    init(safeURL: Bool?) { safe_url = safeURL; encrypted = nil;vote = nil;forward = nil;remind_at = nil; attachments = nil }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        safe_url = c.contains(.safe_url) ? ((try? c.decode(Bool.self, forKey: .safe_url)) ?? false) : nil
        encrypted = try? c.decode(Bool.self, forKey: .encrypted)
        vote = try? c.decode(ChatPoll.self,forKey:.vote)
        forward = try? c.decode(ChatForwardOrigin.self,forKey:.forward)
        remind_at = try? c.decode(Double.self,forKey:.remind_at)
        attachments = try? c.decode([ChatJSON].self, forKey: .attachments)
    }
}

struct ChatDisplaySettings: Decodable {
    let hide_post_url_preview: Bool?
    let allow_read_status: Bool?
    let allow_edit_message: Bool?
    let allow_edit_message_time_within_min: Int64?
    let policy: ChatServerPolicy
    enum CodingKeys: String, CodingKey { case hide_post_url_preview, allow_read_status, allow_edit_message, allow_edit_message_time_within_min }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hide_post_url_preview = try c.decodeIfPresent(Bool.self, forKey: .hide_post_url_preview)
        allow_read_status = try c.decodeIfPresent(Bool.self, forKey: .allow_read_status)
        allow_edit_message = try c.decodeIfPresent(Bool.self, forKey: .allow_edit_message)
        allow_edit_message_time_within_min = try c.decodeIfPresent(Int64.self, forKey: .allow_edit_message_time_within_min)
        policy = try ChatServerPolicy(from: decoder)
    }
    var editPolicy: ChatMessageEditPolicy {
        .init(enabled: allow_edit_message == true, minutes: allow_edit_message_time_within_min ?? 0)
    }
    var hidesPreviews: Bool { hide_post_url_preview != false }
}

struct ChatIndexedLinkPreview: Identifiable {
    let index: Int
    let preview: ChatLinkPreview
    var id: Int { index }
}

/// Shared metadata visibility rules for joined timelines and read-only channel previews.
enum ChatLinkPreviewPolicy {
    static func cards(in post:ChatPost,hidden:Bool) -> [ChatIndexedLinkPreview] {
        guard !hidden,post.props?.encrypted != true,post.props?.safe_url != false,(post.delete_at ?? 0) == 0 else { return [] }
        return (post.url_props ?? []).enumerated().compactMap { index,preview in
            guard !preview.hidden,preview.url.flatMap(ChatMessageLinks.webURL) != nil else { return nil }
            return ChatIndexedLinkPreview(index:index,preview:preview)
        }
    }
}

extension ChatAPIClient {
    /// The NAS serves its stored preview image; never attach credentials to an external image URL.
    func linkPreviewImageData(postID: Int64, imageURL: String) async throws -> Data {
        guard ChatMessageLinks.webURL(imageURL) != nil else { throw ChatAPIError.invalidResponse }
        let request = try requestForCall(api: "SYNO.Chat.Post.File", method: "og", version: 2,
                                        parameters: ["post_id": .integer(postID), "url": .string(imageURL)])
        let (bytes, response) = try await network.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType?.hasPrefix("image/") == true, bytes.count <= 4 * 1024 * 1024 else { throw ChatAPIError.invalidResponse }
        return bytes
    }
}
