import SwiftUI

/// Opens the member list, and points out when someone cannot open an encrypted conversation.
struct NativeMembersButton: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject var access: ChatMemberAccessRecovery
    let action: () -> Void
    private var needsAttention: Bool {
        guard let channel = model.selectedChannel, channel.encrypted, model.canRead(channel.id) else { return false }
        return !model.membersWithoutAccess(channel.id).subtracting([model.userID].compactMap { $0 }).isEmpty
    }
    private var count: Int? { model.selectedChannel.flatMap(model.headerMemberCount) }
    private var label: String { NativeLocalizedStrings.text(needsAttention ? "Conversation members. Someone can’t open this conversation." : "Conversation members") }
    private var countLabel: String { count.map { NativeLocalizedStrings.count("%lld members", Int64($0)) } ?? "" }
    /// Live events cover changes while connected; one read covers what happened before.
    private var checkKey: String? {
        guard let channel = model.selectedChannel, channel.encrypted, model.connected, model.canRead(channel.id) else { return nil }
        return "\(model.accountGeneration):\(channel.id)"
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "person.2").overlay(alignment: .topTrailing) {
                    if needsAttention { Circle().fill(NativeChatColors.warning).frame(width: 7, height: 7).offset(x: 4, y: -3) }
                }
                if let count { Text(verbatim: "\(count)").font(.system(size: 12, weight: .medium)).monospacedDigit() }
            }
        }
        .help(countLabel.isEmpty ? label : label + "\n" + countLabel).accessibilityLabel(label).accessibilityValue(countLabel).disabled(model.selection == nil || !model.connected)
        .task(id: checkKey) {
            guard checkKey != nil, let id = model.selection else { return }
            await model.refreshMemberAccess(channelID: id)
        }
    }
}

/// One member's status in an encrypted conversation, with the way to repair it.
struct NativeMemberAccessRow: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject var access: ChatMemberAccessRecovery
    let channel: ChatChannel
    let user: ChatUser
    let busy: Bool
    let refresh: () -> Void
    @State private var confirming = false
    @State private var working = false
    @State private var failure: String?
    @State private var visible = false
    private var lacksAccess: Bool { model.membersWithoutAccess(channel.id).contains(user.user_id) }

    var body: some View {
        if lacksAccess, user.user_id != model.userID {
            VStack(alignment: .leading, spacing: 5) {
                Label("Can’t open this conversation", systemImage: "key.slash").font(.nativeDetail).foregroundColor(NativeChatColors.warning)
                if model.accessRecoveryUnconfirmed(user.user_id, channelID: channel.id) {
                    HStack(spacing: 8) {
                        Text("Restoring access was not confirmed.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                        Button("Check again", action: refresh).font(.nativeDetail).disabled(busy)
                    }
                } else if !model.canRead(channel.id) {
                    Text(model.unreadableReason(channel.id,whenLocked:NativeLocalizedStrings.text("Unlock this conversation to restore their access."))).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                } else if !ChatEncryptedChannelInvitation.hasUsablePublicKey(user) {
                    Text("They need to set up Chat encryption first.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    if user.canStartConversation { NativeEncryptionReminderButton(model: model, user: user) }
                } else {
                    Button(working ? "Restoring…" : "Restore access…") { confirming = true }.font(.nativeDetail)
                        .accessibilityLabel(Text("Restore access for \(model.displayName(user))"))
                        .disabled(busy || working || !model.canRestoreAccess(for: user, channel: channel))
                }
                if let failure { Text(failure).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
            }
            .onAppear { visible = true }.onDisappear { visible = false }
            .confirmationDialog("Restore access for \(model.displayName(user))?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Restore access") { restore() }
                Button("Cancel", role: .cancel) { }
            } message: { Text("They will be able to read this encrypted conversation again, including earlier messages. Check with them first if you did not expect their encryption to be reset.") }
        }
    }
    private func restore() {
        guard !working else { return }
        working = true; failure = nil
        let session = model.accountGeneration, name = model.displayName(user)
        // The request is not tied to this window: closing it must not hide a sent request's result.
        Task { @MainActor in
            defer { working = false }
            do { try await model.restoreAccess(for: user, channelID: channel.id) }
            catch is CancellationError { }
            catch {
                let unconfirmed = model.accessRecoveryUnconfirmed(user.user_id, channelID: channel.id)
                failure = unconfirmed ? nil : error.localizedDescription
                if !visible, !unconfirmed, session == model.accountGeneration { model.error = NativeLocalizedStrings.objects("Access for %@ was not restored. %@", name, error.localizedDescription) }
            }
        }
    }
}
