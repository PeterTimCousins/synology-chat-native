import SwiftUI

struct NativeChannelGuestsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject private var actions: ChatGuestManagement
    let channelID: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: ChatChannelGuestsSnapshot?
    @State private var busy = false
    /// Set while a change runs. Hiding earlier messages reads and writes before `actions` is busy.
    @State private var changing = false
    @State private var failure: String?
    @State private var notice: String?
    @State private var task: Task<Void, Never>?
    @State private var request = UUID()
    @State private var epoch = -1
    @State private var showEditor = false
    @State private var editingGuest: ChatChannelGuest?
    @State private var confirmation: ChatGuestChange?
    @State private var dismissingPending = false
    @State private var query = ""
    private var pending: ChatGuestActionRecord? { actions.pending[channelID] }
    private var canChange: Bool { !busy && !actions.busy && actions.recoveryError == nil && pending == nil }
    init(model: NativeChatPreviewModel, channelID: Int64) { self.model = model; self.actions = model.guestManagement; self.channelID = channelID }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Channel guests").nativeDialogTitle()
                    if let snapshot { Text(model.title(snapshot.channel)).foregroundColor(NativeChatColors.muted) }
                }
                Spacer()
                NativeRefreshButton { run() }.disabled(busy || actions.busy)
                NativeCloseButton { dismiss() }.disabled(changing).keyboardShortcut(.cancelAction)
            }.nativeDialogBar()
            Divider()
            NativeWaitingNotificationNotice(model: model)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if busy { ProgressView("Checking guest registrations…") }
                    if let failure { Text(failure).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
                    if let error = actions.recoveryError { Text(error).foregroundColor(NativeChatColors.warning).font(.nativeInterface) }
                    if let notice { Text(notice).foregroundColor(NativeChatColors.success).font(.nativeInterface) }
                    if pending != nil {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("A guest request has an unconfirmed result", systemImage: "exclamationmark.arrow.triangle.2.circlepath").font(.nativeHeading)
                            Text("Refresh to check registrations. Requests are never retried automatically. Email delivery cannot be checked here.").font(.nativeInterface)
                            Button("Review pending result…") { dismissingPending = true }.disabled(busy || actions.busy)
                        }.foregroundColor(NativeChatColors.warning).padding(16).frame(maxWidth: .infinity, alignment: .leading).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    if let snapshot {
                        if snapshot.policy.allow_guest {
                            HStack {
                                Text("Invite a guest to this private channel.").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                                Spacer()
                                Button("Invite guest…") { editingGuest = nil; showEditor = true }.disabled(!canChange)
                            }
                        } else {
                            Label("New guest access is disabled on this server. Existing registrations are shown below.", systemImage: "person.crop.circle.badge.exclamationmark")
                                .font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                        }
                        if snapshot.guests.isEmpty { Label("No guest registrations", systemImage: "person.crop.circle.badge.questionmark").font(.nativeHeading).padding(.vertical, 24) }
                        else { TextField("Find a guest", text: $query).textFieldStyle(.nativeDialog).accessibilityLabel("Find a guest") }
                        let matches = snapshot.guests.filter { model.guestMatches($0, query) }
                        if matches.isEmpty, !snapshot.guests.isEmpty { Text("No matching guests.").foregroundColor(NativeChatColors.muted) }
                        ForEach(matches) { guest in guestRow(guest) }
                    }
                    Text("Opening or refreshing this list sends no invitations and changes no guest access.")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.frame(width: 650, height: 590).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
            .nativeChatAppearance().tint(NativeChatColors.accent)
            // Hiding earlier messages comes before the invitation. Stopping between the two would leave only the first.
            .interactiveDismissDisabled(changing)
            .modifier(NativeUnfinishedWorkTracking(model: model, work: changing || actions.busy ? .submission : showEditor ? .openEditor : nil))
            .onAppear { epoch = model.accountGeneration; model.conversationLibraryVisible = true; run() }
            .onDisappear { request = UUID(); task?.cancel(); model.conversationLibraryVisible = false }
            .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
            .onChange(of: model.connected) { if !$0 { dismiss() } }
            .onChange(of: model.selection) { if $0 != channelID { dismiss() } }
            .sheet(isPresented: $showEditor) {
                NativeGuestEditor(model: model, guest: editingGuest, offersHistoryHiding: snapshot.map { model.offersHistoryHiding($0.channel) } == true) { change, hidesHistory in showEditor = false; run(change, hidesHistory: hidesHistory) }
            }
            .alert("Confirm guest action", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } })) {
                Button("Cancel", role: .cancel) { confirmation = nil }
                if let confirmation {
                    switch confirmation {
                    case .remove: Button("Remove guest", role: .destructive) { let change = self.confirmation; self.confirmation = nil; run(change) }
                    case .resend: Button("Send invitation email") { let change = self.confirmation; self.confirmation = nil; run(change) }
                    default: EmptyView()
                    }
                }
            } message: {
                if case .remove(let guest) = confirmation { Text("Remove \(guest.email) from this channel? Their channel access will be removed.") }
                if case .resend(let guest) = confirmation { Text("Ask Synology Chat to send another invitation email to \(guest.email)? This does not verify delivery.") }
            }
            .alert("Dismiss the pending result?", isPresented: $dismissingPending) {
                Button("Keep pending", role: .cancel) { }
                Button("Dismiss pending result") {
                    guard let pending else { return }
                    do { try actions.dismissPending(pending); notice = "Pending result dismissed. No request was repeated or undone." }
                    catch { failure = error.localizedDescription }
                }
            } message: {
                Text("The request may have reached Synology Chat. Refresh and check registrations first. Dismissing clears only the local pending record; it does not undo or retry the request. Another invitation or resend could send a duplicate email.")
            }
    }
    private func guestRow(_ guest: ChatChannelGuest) -> some View {
        HStack(alignment: .top, spacing: 14) {
            if guest.user_id > 0, let user = model.directoryUser(guest.user_id) { NativeUserAvatar(avatars: model.avatars, user: user, name: model.guestName(guest) ?? guest.email, size: 32) }
            else { Image(systemName: "person.crop.circle").font(.title).foregroundColor(NativeChatColors.muted).frame(width: 32).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 5) {
                if let name = model.guestName(guest) {
                    Text(verbatim: name).font(.nativeHeading).textSelection(.enabled)
                    Text(verbatim: guest.email).font(.nativeInterface).textSelection(.enabled)
                } else { Text(guest.email).font(.nativeHeading).textSelection(.enabled) }
                Text(guest.statusLabel).font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                if let expiration = guest.expiration { Text("Expires \(model.formattedDate(expiration, dateOnly: true))").font(.nativeDetail) }
                else { Text("No expiry").font(.nativeDetail) }
            }
            Spacer(minLength: 0)
            Menu {
                Button("Change expiry…") { editingGuest = guest; showEditor = true }
                if guest.user_id == 0, guest.status == "uninvited" { Button("Resend invitation email…") { confirmation = .resend(guest) } }
                Divider()
                Button("Remove guest…", role: .destructive) { confirmation = .remove(guest) }
            } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).menuIndicator(.hidden).tint(NativeChatColors.muted).fixedSize().disabled(!canChange)
                .accessibilityLabel("Guest actions for " + guest.email)
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
    }
    private func run(_ change: ChatGuestChange? = nil, hidesHistory: Bool = false) {
        guard !busy, !actions.busy else { return }
        task?.cancel(); let token = UUID(); request = token; busy = true; changing = change != nil; failure = nil; notice = nil
        let original = snapshot
        if change == nil { snapshot = nil; if actions.recoveryError != nil { actions.retryRecovery() } }
        task = Task { @MainActor in
            defer { if request == token { busy = false; changing = false } }
            do {
                let value: ChatChannelGuestsSnapshot
                if let change, let original, hidesHistory { value = try await model.archiveThenInviteGuest(change, original: original) }
                else if let change, let original { value = try await model.changeChannelGuest(change, original: original) }
                else { value = try await model.loadChannelGuests(channelID: channelID) }
                try Task.checkCancellation(); guard request == token else { return }
                snapshot = value
                if let change {
                    switch change {
                    case .invite: notice = "Guest registration confirmed. Synology Chat handles the invitation email."
                    case .expiry: notice = "Guest expiry updated."
                    case .remove: notice = "Guest removed from this channel."
                    case .resend: notice = "Invitation email requested. Delivery is not verified."
                    }
                } else { try actions.reconcile(value) }
            } catch is CancellationError { }
            catch { if request == token { failure = error.localizedDescription } }
        }
    }
}

private struct NativeGuestEditor: View {
    let model: NativeChatPreviewModel
    let guest: ChatChannelGuest?
    let offersHistoryHiding: Bool
    let submit: (ChatGuestChange, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var language = "enu"
    @State private var noExpiry = true
    @State private var day = Date()
    @State private var hidesHistory = false
    @State private var confirming = false
    private var changed: Bool {
        guard let guest else { return !email.isEmpty || language != "enu" || !noExpiry || hidesHistory }
        return noExpiry != (guest.expire_at == 0) || !noExpiry && day != guest.expiration
    }
    private var expiration: Int64? { try? ChatGuestInput.expiration(day: noExpiry ? nil : day) }
    private var emailProblem: String? {
        guard !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do { _ = try ChatGuestInput.email(email); return nil } catch { return error.localizedDescription }
    }
    private var valid: Bool { expiration != nil && (guest != nil || (try? ChatGuestInput.email(email)) != nil) && (guest == nil || expiration != guest?.expire_at) }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(guest == nil ? "Invite a channel guest" : "Change guest expiry").nativeDialogTitle()
            if let guest { Text(guest.email).font(.nativeHeading).textSelection(.enabled) }
            else {
                TextField("Guest email address", text: $email).textFieldStyle(.nativeDialog).accessibilityLabel("Guest email address")
                if let emailProblem { Text(emailProblem).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
                Picker("Invitation language", selection: $language) { ForEach(ChatGuestInput.languages, id: \.0) { Text($0.1).tag($0.0) } }
                Text("Synology Chat will send an invitation email. Guests can read the channel’s earlier messages unless you hide them.")
                    .font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            }
            if guest == nil, offersHistoryHiding {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Hide earlier messages from new members", isOn: $hidesHistory).toggleStyle(.checkbox)
                    Text("Moves all current messages in this channel to the archive for everyone. Existing members can still read them in Archive history.")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            Toggle("No expiry", isOn: $noExpiry).toggleStyle(.checkbox)
            if !noExpiry {
                DatePicker("Expiry date", selection: $day, displayedComponents: .date)
                Text("Access expires at the end of this date in \(TimeZone.current.identifier).").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                if expiration == nil { Text("Choose a date that has not passed.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
            }
            HStack {
                Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(guest == nil ? "Send invitation" : "Save expiry") {
                    guard let expiration else { return }
                    if let guest { submit(.expiry(guest, expireAt: expiration), false) }
                    else if hidesHistory { confirming = true }
                    else { invite(hiding: false) }
                }.disabled(!valid).keyboardShortcut(.return, modifiers: .command)
            }
        }.padding(20).frame(width: 520).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
            .modifier(NativeHistoryHidingConfirmation(isPresented: $confirming) { invite(hiding: true) })
            .modifier(NativeUnfinishedWorkTracking(model: model, work: changed ? .form : nil))
            .onAppear { if let guest { email = guest.email; noExpiry = guest.expire_at == 0; day = guest.expiration ?? Date() } }
    }
    private func invite(hiding: Bool) {
        guard let expiration else { return }
        submit(.invite(email: email, expireAt: expiration, language: language), hiding)
    }
}
