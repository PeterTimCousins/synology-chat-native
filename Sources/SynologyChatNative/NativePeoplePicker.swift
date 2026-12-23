import SwiftUI

/// A searchable checklist of people, shared by the forms that make a channel.
struct NativePeoplePicker: View {
    @ObservedObject var model: NativeChatPreviewModel
    let people: [ChatUser]
    @Binding var selected: Set<Int64>
    var requiresKeys = false
    var height: CGFloat = 170
    /// Lets a form turn off its default button, so Return in the search does not submit the form.
    var onSearchFocus: (Bool) -> Void = { _ in }
    @State private var query = ""
    @FocusState private var searching: Bool
    private var matches: [ChatUser] {
        people.filter { ChatNameFormat.matches($0, query: query) }
            .sorted { model.displayName($0).localizedCaseInsensitiveCompare(model.displayName($1)) == .orderedAscending }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Find a person", text: $query).textFieldStyle(.nativeDialog).accessibilityLabel("Find a person")
                    .focused($searching).onChange(of: searching) { onSearchFocus($0) }.onDisappear { onSearchFocus(false) }
                Text("\(selected.count) selected").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(matches, id: \.user_id) { row($0) }
                    if matches.isEmpty { Text("No matching people").font(.nativeInterface).foregroundColor(NativeChatColors.muted).frame(maxWidth: .infinity).padding(16) }
                }.padding(6)
            }.frame(height: height).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
    private func row(_ user: ChatUser) -> some View {
        let eligible = !requiresKeys || ChatEncryptedChannelInvitation.hasUsablePublicKey(user)
        return HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { selected.contains(user.user_id) }, set: { if $0 { selected.insert(user.user_id) } else { selected.remove(user.user_id) } })) {
                HStack(spacing: 8) {
                    NativeUserAvatar(avatars: model.avatars, user: user, name: model.displayName(user), size: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.displayName(user)).font(.system(size: 13, weight: .medium))
                        if let extra = model.additionalName(user) { Text(extra).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                        if !eligible { Text("Needs Chat encryption keys").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                    }
                    Spacer(minLength: 0)
                }.padding(.vertical, 3).checkboxCentred()
            }.toggleStyle(.checkbox).disabled(!eligible)
            if !eligible { NativeEncryptionReminderButton(model: model, user: user) }
        }.padding(.horizontal, 8).background(selected.contains(user.user_id) ? NativeChatColors.selected : Color.clear).clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// What to do when a channel exists but adding people to it did not finish.
struct NativeAddPeopleFailure: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channel: ChatChannel
    let failure: String
    @State private var addingPeople = false
    @State private var reviewing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Adding the people you chose did not finish.", systemImage: "exclamationmark.triangle").font(.nativeHeading).foregroundColor(NativeChatColors.warning)
            Text(failure).font(.nativeInterface).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if model.pendingInvitations[channel.id] != nil || model.invitationRecoveryError != nil {
                Button("Review invitation…") { reviewing = true }
            } else {
                Button("Add people…") { addingPeople = true }.disabled(!model.canInviteMembers(channel))
            }
        }
        .sheet(isPresented: $addingPeople) { NativeAddMembersView(model: model, channel: channel, existing: []) }
        .sheet(isPresented: $reviewing) { NativePendingChannelActionsView(model: model) }
    }
}
