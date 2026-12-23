import SwiftUI

/// Buttons for the web addresses inside a poll option. They sit next to the option, not inside it,
/// so opening a link can never count as a vote and VoiceOver can reach each one.
struct NativePollChoiceLinks: View {
    let text: String
    let open: (URL) -> Void

    static func destinations(_ text: String) -> [URL] {
        var seen = Set<URL>()
        return ChatMessageLinks.detectedWebLinks(in: text).map(\.url).filter { seen.insert($0).inserted }
    }

    var body: some View {
        let links = Self.destinations(text)
        if !links.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(links, id: \.self) { link in
                    Button { open(link) } label: {
                        Label { Text(verbatim: NativeLocalizedStrings.object("Open %@", link.host ?? "")).lineLimit(1) } icon: { Image(systemName: "arrow.up.right.square") }
                    }
                    .buttonStyle(NativeLinkButtonStyle()).font(.nativeDetail).help(link.absoluteString)
                    .accessibilityLabel(NativeLocalizedStrings.object("Open website: %@", link.absoluteString))
                }
            }
        }
    }
}
