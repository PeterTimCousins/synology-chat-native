import SwiftUI

/// Everyone in a private channel sees the same current history, so hiding it from new
/// people means moving it to the archive for the whole channel first.
struct NativeHistoryHidingToggle: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channelID: Int64
    @Binding var isOn: Bool
    let review: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Hide earlier messages from new members", isOn: $isOn).toggleStyle(.checkbox)
            Text("Moves all current messages in this channel to the archive for everyone. Existing members can still read them in Archive history.")
                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            if isOn, model.pendingHistoryArchives[channelID] != nil && !model.channelManagementBusy || model.channelActionRecoveryError != nil {
                HStack {
                    Text("Archiving is not confirmed. Check it before adding anyone.").font(.nativeInterface).foregroundColor(NativeChatColors.warning)
                    Spacer(); Button("Pending actions", action: review)
                }
            }
        }
    }
}

struct NativeHistoryHidingConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    let action: () -> Void
    func body(content: Content) -> some View {
        content.confirmationDialog("Archive earlier messages first?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Archive and add", role: .destructive, action: action)
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("All current messages in this channel move to the archive for everyone, and this cannot be undone. No one is added unless archiving is confirmed.")
        }
    }
}
