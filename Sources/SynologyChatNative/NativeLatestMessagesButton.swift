import SwiftUI

/// The one way back to the newest message. It also says when messages have arrived below the reader.
struct NativeLatestMessagesButton: View {
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        let count = model.newMessageCount
        Button { model.showLatestMessages() } label: {
            Label {
                Text(verbatim: count > 0 ? NativeLocalizedStrings.count("%lld new messages", Int64(min(count, 9999)))
                     : NativeLocalizedStrings.text("Latest messages"))
            } icon: { Image(systemName: "arrow.down") }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundColor(count > 0 ? NativeChatColors.onFill : NativeChatColors.text)
        .background(count > 0 ? NativeChatColors.fill : NativeChatColors.surface, in: Capsule())
        .overlay(Capsule().stroke(count > 0 ? NativeChatColors.fill : NativeChatColors.separator, lineWidth: 1))
        .help("Go to the latest message")
        .accessibilityHint(Text("Go to the latest message"))
        .disabled(model.isEditingMessage)
    }
}
