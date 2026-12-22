import Foundation
import SwiftUI

enum ChatHashtags {
    private static let punctuation = "|~!@#$%^&*()+\\[]'\":{}?;,/=><`"
    private static let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        .union(CharacterSet(charactersIn: punctuation))
    static let inlinePattern = #"(?<!\S)#[^\s\p{Cc}\Q"# + punctuation + #"\E]+"#
    // Indexed tags in message bodies may contain periods. The separate
    // command for adding a tag to a post uses a stricter grammar.
    static func valid(_ tag: String) -> Bool {
        validInline(tag) && !tag.contains(".")
    }
    static func validInline(_ tag: String) -> Bool {
        !tag.isEmpty && tag.utf16.count <= 32 && !tag.unicodeScalars.contains { forbidden.contains($0) }
    }
    static func destination(_ tag: String) -> URL? {
        guard validInline(tag) else { return nil }
        var parts = URLComponents(); parts.scheme = "synology-chat-hashtag"; parts.host = "browse"
        parts.queryItems = [.init(name:"tag",value:tag)]
        return parts.url
    }
    static func tag(from url: URL) -> String? {
        guard url.scheme == "synology-chat-hashtag", url.host == "browse", url.path.isEmpty,
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              let items = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems, items.count == 1,
              items[0].name == "tag", let tag = items[0].value, validInline(tag) else { return nil }
        return tag
    }
    static func attributed(_ token: String, enabled: Bool) -> AttributedString {
        var result = AttributedString(token)
        if enabled, let url = destination(String(token.dropFirst())) {
            result.link = url
            result.foregroundColor = NativeChatColors.accent
        }
        return result
    }
}
struct NativeHashtagDestination: Hashable, Identifiable {
    let name: String
    let channelID: Int64
    var id: Self { self }
}
