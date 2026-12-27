import Foundation
import AppKit

/// Web navigation is explicit and separate from authenticated NAS API requests.
enum ChatMessageLinks {
    // Case-insensitive matching retains existing web behavior. LINE itself
    // is accepted only with the vendor's literal lowercase scheme.
    static let labelledLinks = try! NSRegularExpression(pattern: #"<((?:https?://|line://)[^<>\s|]+)\|([^<>]+)>"#, options: .caseInsensitive)
    private static let applicationLinks = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])line://[^\s<>]+"#, options: .caseInsensitive)
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func detectedWebLinks(in text: String) -> [(range: NSRange, url: URL)] {
        guard let detector = linkDetector else { return [] }
        return detector.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).compactMap { match in
            guard let raw = match.url?.absoluteString, let url = webURL(raw) else { return nil }
            return (match.range, url)
        }
    }

    static func renderedDestinations(_ text:String) -> Set<URL> {
        func links(_ blocks:[ChatMessageFormatting.Block]) -> [URL] {
            blocks.flatMap { block -> [URL] in
                if block.kind == .code { return [] }
                if let children = block.children { return links(children) }
                return ChatMessageFormatting.inline(block.text,hashtagLinks:false,calendarLinks:false).runs.compactMap { $0.link.flatMap { messageURL($0.absoluteString) } }
            }
        }
        return Set(links(ChatMessageFormatting.blocks(text)))
    }
    /// "<https://a.test|https://b.test>" shows one address and opens another, so the real one is shown first.
    static func isDisguised(_ destination:URL,in text:String) -> Bool {
        func host(_ url:URL) -> String {
            let host = (url.host ?? "").lowercased()
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        func check(_ block:ChatMessageFormatting.Block) -> Bool {
            if let children = block.children { return children.contains(where:check) }
            guard block.kind != .code else { return false }
            return NativeInlineLink.links(in:ChatMessageFormatting.inline(block.text,hashtagLinks:false,calendarLinks:false)).contains { link in
                guard link.destination == destination,link.label != destination.absoluteString else { return false }
                let shown = webURL(link.label).map { [$0] } ?? detectedWebLinks(in:link.label).map(\.url)
                return shown.contains { host($0) != host(destination) }
            }
        }
        return text.contains("|") && ChatMessageFormatting.blocks(text).contains(where:check)
    }
    /// Before macOS 14 an address with "é" in its path is refused until that letter is percent-encoded.
    static func url(_ value: String) -> URL? { URL(string: value) ?? URL(string: percentEncoded(value)) }
    /// Changes only letters outside ASCII after the host. What is already encoded stays as it is.
    static func percentEncoded(_ value: String) -> String {
        guard let scheme = value.range(of: "://"), let path = value[scheme.upperBound...].firstIndex(where: { "/?#".contains($0) }) else { return value }
        let ascii = CharacterSet(charactersIn: "\u{0}"..."\u{7F}")
        return value[..<path] + (value[path...].addingPercentEncoding(withAllowedCharacters: ascii) ?? String(value[path...]))
    }
    static func webURL(_ value: String) -> URL? {
        guard value.count <= 8192, let url = url(value),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              !(value.removingPercentEncoding ?? value).unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !(parts.queryItems ?? []).contains(where: { ["_sid", "synotoken"].contains($0.name.lowercased()) }) else { return nil }
        return url
    }

    static func messageURL(_ value: String) -> URL? { webURL(value) ?? applicationURL(value) }

    /// The vendor message grammar allowlists LINE only. These destinations need
    /// a separate explicit application handoff; they are never web assets.
    static func applicationURL(_ value: String) -> URL? {
        let authority = value.dropFirst("line://".count).prefix { !"/?#".contains($0) }
        guard value.count <= 8192, value.hasPrefix("line://"),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              !value.contains("\\"), let decoded = value.removingPercentEncoding,
              !decoded.contains("\\"), !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: value), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "line", let host = parts.host, !host.isEmpty,
              !authority.contains(":"), !host.contains(":"), !host.contains("@"),
              parts.user == nil, parts.password == nil, parts.port == nil,
              !(parts.queryItems ?? []).contains(where: { ["_sid", "synotoken"].contains($0.name.lowercased()) }) else { return nil }
        return url
    }

    static func attributed(_ text: String) -> AttributedString {
        let result = NSMutableAttributedString(string: text)
        for match in labelledLinks.matches(in: result.string, range: NSRange(location: 0, length: result.length)).reversed() {
            let raw = (result.string as NSString).substring(with: match.range(at: 1))
            guard let url = messageURL(raw) else { continue }
            let label = (result.string as NSString).substring(with: match.range(at: 2))
            result.replaceCharacters(in: match.range, with: NSAttributedString(string: label, attributes: [.link: url]))
        }
        // Reserve every LINE-looking candidate, even an invalid one, so a
        // nested http URL cannot turn a rejected app link into a different link.
        let candidates = applicationLinks.matches(in: result.string, range: NSRange(location: 0, length: result.length))
        for match in candidates {
            guard result.attribute(.link, at: match.range.location, effectiveRange: nil) == nil,
                  let url = applicationURL((result.string as NSString).substring(with: match.range)) else { continue }
            result.addAttribute(.link, value: url, range: match.range)
        }
        for link in detectedWebLinks(in: result.string) {
            guard !candidates.contains(where: { NSIntersectionRange($0.range, link.range).length > 0 }),
                  result.attribute(.link, at: link.range.location, effectiveRange: nil) == nil else { continue }
            result.addAttribute(.link, value: link.url, range: link.range)
        }
        return AttributedString(result)
    }
}

enum ChatMessageLinkSource { case body,botText(String),card(Int),library(String),pollOption(String) }
struct ChatMessageLinkReview:Identifiable {
    let id = UUID()
    let post:ChatPost
    let channel:ChatChannel
    let destination:URL
    let source:ChatMessageLinkSource
    let accountGeneration:Int
    let keyGeneration:Int
    let requiresConfirmation:Bool
    var flaggedByServer = false
}
enum ChatMessageLinkOpenResult { case opened,confirmation(ChatMessageLinkReview) }
