import AppKit

/// Links inside a PDF somebody sent: websites, and a new e-mail to one address. Anything else is left alone.
enum NativePDFLinks {
    static func destination(_ url: URL) -> URL? {
        if let web = ChatMessageLinks.webURL(url.absoluteString) { return web }
        guard url.scheme?.lowercased() == "mailto" else { return nil }
        // The document does not get to fill in more people, a subject or a text.
        let raw = String(url.absoluteString.dropFirst("mailto:".count).prefix { $0 != "?" && $0 != "#" })
        guard let address = raw.removingPercentEncoding, address.count <= 320,
              address.split(separator: "@", omittingEmptySubsequences: false).filter({ !$0.isEmpty }).count == 2,
              address.filter({ $0 == "@" }).count == 1,
              !address.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) || ",;:/<>\"\\".unicodeScalars.contains($0) }) else { return nil }
        return URL(string: "mailto:" + raw)
    }
    @MainActor static func open(_ url: URL) {
        if let destination = destination(url) { NSWorkspace.shared.open(destination) }
    }
}
