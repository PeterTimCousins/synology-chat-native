import SwiftUI

/// Asks one person to set up Chat encryption. The server sends them a notification,
/// so it always needs a confirmation and is offered once per person until sign-out.
struct NativeEncryptionReminderButton: View {
    @ObservedObject var model: NativeChatPreviewModel
    let user: ChatUser
    @State private var confirm = false
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            switch model.encryptionReminders[user.user_id] {
            case .sent: Text("Reminder sent").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            case .unconfirmed: Text("Reminder not confirmed").font(.nativeDetail).foregroundColor(NativeChatColors.warning)
            case nil:
                Button("Ask to set up…") { confirm = true }.font(.nativeDetail).disabled(working || !model.canRemindAboutEncryption(user))
                    .accessibilityLabel(Text("Ask \(model.displayName(user)) to set up encryption"))
            }
            if let failure { Text(failure).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
        }
        .confirmationDialog("Ask \(model.displayName(user)) to set up encryption?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Send reminder") {
                working = true; failure = nil
                Task { @MainActor in
                    defer { working = false }
                    do { try await model.remindAboutEncryption(user) }
                    catch is CancellationError { }
                    catch { failure = model.encryptionReminders[user.user_id] == nil ? error.localizedDescription : nil }
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: { Text("Synology Chat will notify them. They can join encrypted conversations after they set up encryption.") }
    }
}

/// Shown when encryption is unlocked but this conversation's key does not open with it,
/// which happens after an encryption reset. Unlocking again cannot help.
struct NativeUnusableChannelKeyNotice: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channel: ChatChannel
    let close: () -> Void
    @State private var confirmLeave = false
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("This conversation can't be opened with your current encryption key.", systemImage: "key.slash").font(.nativeHeading)
            Text("This usually happens after your encryption was reset. Someone else in the conversation can open Conversation members and choose Restore access for you. You can then read it again, including earlier messages.").font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            if channel.type == "anonymous", channel.supportsClosing, model.channelPermissions?.allows("channel_close") == true {
                Button("Close conversation…", action: close).disabled(model.channelManagementBusy)
            } else if model.canLeaveDiscoveredChannel(channel) {
                Button("Leave channel…") { confirmLeave = true }.disabled(working)
            }
            if let failure { Text(failure).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
        }
        .confirmationDialog("Leave this channel?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave channel", role: .destructive) {
                working = true; failure = nil
                Task { @MainActor in
                    defer { working = false }
                    do { try await model.leaveDiscoveredChannel(channel) }
                    catch is CancellationError { }
                    catch { failure = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: { Text("Someone still in the channel will need to add you again before you can read new messages.") }
    }
}
