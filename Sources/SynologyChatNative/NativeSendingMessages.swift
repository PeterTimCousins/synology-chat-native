import SwiftUI

/// Messages the server has not confirmed yet, above the message box they were written in.
struct NativeSendingMessages: View {
    @ObservedObject var model: NativeChatPreviewModel
    var rootID: Int64? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.pendingMessages.filter { $0.channelID == model.selection && $0.rootID == rootID }) { message in
                Row(text: ChatMessageFormatting.inline(message.text, mentions: model.mentionNames, hashtagLinks: false))
            }
        }
    }

    private struct Row: View {
        let text: AttributedString
        /// Most messages are confirmed before anyone could read this.
        @State private var late = false
        var body: some View {
            Group {
                if late {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(text).font(.nativeInterface).lineLimit(3).environment(\.openURL, OpenURLAction { _ in .discarded })
                        Spacer(minLength: 0)
                        Text("Sending…").font(.nativeDetail)
                    }
                    .foregroundColor(NativeChatColors.muted).padding(.horizontal, 24).padding(.vertical, 6)
                    .accessibilityElement(children: .combine)
                } else { Color.clear.frame(height: 0) }
            }
            .task { if (try? await Task.sleep(nanoseconds: 400_000_000)) != nil { late = true } }
        }
    }
}
