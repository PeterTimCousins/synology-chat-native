import SwiftUI

/// Kept apart from the main model so a typing event redraws one line, not the window.
@MainActor
final class NativeTypingPresence: ObservableObject {
    @Published private(set) var status: ChatTypingStatus?
    func update(_ value: ChatTypingStatus?) { if status != value { status = value } }

    static func text(for others: [Int64], names: [Int64: String]) -> String? {
        switch others.count {
        case 0: return nil
        case 1:
            if let name = names[others[0]], !name.isEmpty { return NativeLocalizedStrings.object("%@ is typing…", name) }
            return NativeLocalizedStrings.count("%lld people are typing…", 1)
        default: return NativeLocalizedStrings.count("%lld people are typing…", Int64(others.count))
        }
    }
}

/// Fits inside the space already below a composer, so it never moves the conversation.
struct NativeTypingIndicator: View {
    @ObservedObject var presence: NativeTypingPresence
    let channelID: Int64?
    var threadID: Int64 = 0
    let ownerID: Int64?
    let names: [Int64: String]
    private var text: String? {
        guard let status = presence.status, status.channelID == channelID else { return nil }
        return NativeTypingPresence.text(for: status.others(inThread: threadID, excluding: ownerID), names: names)
    }
    var body: some View {
        if let text {
            Text(verbatim: text).font(.system(size: 11)).foregroundColor(NativeChatColors.muted)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)
                .accessibilityLabel(text)
        }
    }
}
