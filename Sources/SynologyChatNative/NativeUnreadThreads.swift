import SwiftUI

extension NativeChatPreviewModel {
    /// Replies in a followed thread that the server still counts as unread.
    func unreadReplyCount(in root: ChatPost) -> Int {
        max(0, channels.first { $0.id == root.channel_id }?.unread_thread?[String(root.id)] ?? 0)
    }
    /// Unread replies across the threads of the open conversation.
    var openConversationUnreadReplies: Int {
        (selectedChannel?.unread_thread ?? [:]).values.reduce(0) { min(9999, $0 + min(9999, max(0, $1))) }
    }
}

/// Shown only while the open conversation has unread replies, which can sit under a much older message.
struct NativeUnreadThreadsButton: View {
    @ObservedObject var model: NativeChatPreviewModel
    let compact: Bool
    let open: () -> Void

    var body: some View {
        let count = model.openConversationUnreadReplies
        if model.connected, count > 0 {
            let label = NativeLocalizedStrings.count("%lld new replies", Int64(count))
            Button(action: open) {
                HStack(spacing: 5) {
                    Image(systemName: "text.bubble.fill")
                    Text(verbatim: compact ? String(count) : label).font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(NativeChatColors.accent)
                .padding(.horizontal, 10).frame(height: 28)
                .overlay(Capsule().stroke(NativeChatColors.accent.opacity(0.6)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain).fixedSize()
            .help("Show threads in this conversation")
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityHint(Text("Show threads in this conversation"))
        }
    }
}
