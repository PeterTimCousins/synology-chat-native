import SwiftUI

struct NativeCreateChannelView:View {
    @ObservedObject var model:NativeChatPreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var epoch:Int
    @State private var name = ""
    @State private var purpose = ""
    @State private var kind = ChatNamedChannelKind.private
    @State private var encrypted = false
    @State private var working = false
    @State private var error:String?
    @State private var creationNeedsCheck = false
    @State private var uncheckedWasEncrypted = false
    @State private var showRecovery = false
    @State private var task:Task<Void,Never>?
    @State private var members:Set<Int64>
    @State private var membersNotice:String?
    @State private var searchingPeople = false
    @State private var editingPurpose = false
    @State private var confirming = false
    @State private var reviewed:Submission?
    @State private var encryptionTurnedOff = false
    /// The values shown in the confirmation, which later changes to the form must not alter.
    private struct Submission { let name:String,purpose:String,kind:ChatNamedChannelKind,encrypted:Bool,people:[ChatUser] }
    /// Set once the channel exists, so a failed invitation is never reported as a failed creation.
    @State private var created:ChatChannel?
    @State private var addFailure:String?
    private let allowsEncryption:Bool
    private let opensChannel:Bool
    private let onCreated:((ChatChannel) -> Void)?
    init(model:NativeChatPreviewModel,members:Set<Int64> = [],encrypted:Bool = false,allowsEncryption:Bool = true,opensChannel:Bool = true,onCreated:((ChatChannel) -> Void)? = nil) {
        self.model = model;self.allowsEncryption = allowsEncryption;self.opensChannel = opensChannel;self.onCreated = onCreated
        _epoch = State(initialValue:model.accountGeneration);_members = State(initialValue:members);_encrypted = State(initialValue:encrypted && allowsEncryption)
    }
    private var offersEncryption:Bool { allowsEncryption && kind == .private && !model.serverPolicy.encryptionDisabled }
    private var peopleNotAdded:String? {
        guard model.cannotAddPeople,!members.isEmpty else { return nil }
        let names = members.map { id in model.directory.first { $0.user_id == id }.map { model.displayName($0) } ?? NativeLocalizedStrings.integer("User %lld",id) }
        return NativeLocalizedStrings.object("Your account cannot add people to channels, so these people won’t be added: %@",names.sorted().joined(separator:", "))
    }
    private var offersPeople:Bool { model.channelPermissions?.allows("channel_invite") == true }
    private var people:[ChatUser] { model.directory.filter { model.canAddDuringCreation(encrypted:false,to:$0) } }
    private var selectedPeople:[ChatUser] {
        guard offersPeople else { return [] }
        return people.filter { members.contains($0.user_id) && model.canAddDuringCreation(encrypted:encrypted,to:$0) }.sorted { model.displayName($0).localizedCaseInsensitiveCompare(model.displayName($1)) == .orderedAscending }
    }
#if DEBUG
    static func renderFixture(model:NativeChatPreviewModel,encrypted:Bool,members:Set<Int64> = [],created:ChatChannel? = nil,addFailure:String? = nil) -> Self {
        var view = Self(model:model,members:members);view._created = State(initialValue:created);view._addFailure = State(initialValue:addFailure);view._name = State(initialValue:"Project-planning");view._purpose = State(initialValue:"Planning and decisions for the team");view._encrypted = State(initialValue:encrypted);return view
    }
#endif
    @ViewBuilder private func result(_ channel:ChatChannel) -> some View {
        Label("Channel created",systemImage:"checkmark.circle.fill").nativeDialogTitle().foregroundColor(NativeChatColors.success)
        Text(model.title(channel)).font(.nativeHeading)
        if let addFailure { NativeAddPeopleFailure(model:model,channel:channel,failure:addFailure) }
        HStack { Spacer();Button("Done") { dismiss() }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.defaultAction) }
    }
    @ViewBuilder private var form:some View {
            Text("New channel").nativeDialogTitle()
            TextField("Channel name",text:$name).textFieldStyle(.nativeDialog).accessibilityLabel("Channel name")
            Text("Up to 64 characters. Use hyphens instead of spaces.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            NativePurposeField(title:"Purpose (optional)",text:$purpose,label:NativeLocalizedStrings.text("Channel purpose"),onFocus:{ editingPurpose = $0 })
            Picker("Visibility",selection:$kind) {
                Text("Private").tag(ChatNamedChannelKind.private)
                if model.channelPermissions?.allows("channel_public") == true { Text("Public").tag(ChatNamedChannelKind.public) }
            }.pickerStyle(.segmented)
            Text(kind == .private ? "Only invited people can access this channel." : "People on this Synology can discover and join this channel.")
                .font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
            if offersEncryption {
                VStack(alignment:.leading,spacing:8) {
                    NativeEncryptionToggle(model:model,title:"Encrypt this channel",creatingChannel:true,isOn:$encrypted,available:model.canCreateNamedChannel && !model.sending)
                    if model.encryptionUnlocked { Text("Uses your existing encryption keys. Invited people must also have Chat encryption set up.")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true) }
                }.padding(14).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
            }
            if encryptionTurnedOff { Text("Encryption is no longer available, so this channel won’t be encrypted. Review your choices before creating it.").font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }
            if let peopleNotAdded { Text(peopleNotAdded).font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }
            if offersPeople {
                VStack(alignment:.leading,spacing:8) {
                    Text("People (optional)").font(.nativeHeading)
                    NativePeoplePicker(model:model,people:people,selected:$members,requiresKeys:encrypted,height:150,onSearchFocus:{ searchingPeople = $0 })
                    if let membersNotice { Text(membersNotice).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }
                }
            }
            if !working,!model.pendingEncryptedCreations.isEmpty || model.encryptedCreationRecoveryError != nil {
                HStack { Text("Encrypted channel creation needs review.").font(.nativeInterface).foregroundColor(NativeChatColors.warning);Spacer();Button("Pending actions") { showRecovery = true } }
            }
            if let error { Text(error).foregroundColor(NativeChatColors.warning).font(.nativeInterface).fixedSize(horizontal:false,vertical:true) }
            if creationNeedsCheck,!uncheckedWasEncrypted || model.pendingEncryptedCreations.isEmpty { NativeClearWarningButton { creationNeedsCheck = false;error = nil } }
            if !name.isEmpty,let validation = ChatNamedChannelInput.validationError(name:name,purpose:purpose) { Text(validation).foregroundColor(NativeChatColors.warning).font(.nativeInterface).fixedSize(horizontal:false,vertical:true) }
            HStack {
                Spacer();Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(working ? "Creating…" : "Create channel") { review() }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(searchingPeople || editingPurpose ? nil : .defaultAction)
                    .disabled(working || creationNeedsCheck || ChatNamedChannelInput.validationError(name:name,purpose:purpose) != nil || !model.canCreateNamedChannel || (encrypted && !model.canCreateEncryptedChannel))
            }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:18) {
            NativeWaitingNotificationNotice(model:model)
            if let created { result(created) } else { form }
        }.padding(20).frame(width:520).disabled(working).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .task { guard epoch == model.accountGeneration else { return };await model.refreshChannelPermissions() }
            .onDisappear { task?.cancel() }
            .modifier(NativeUnfinishedWorkTracking(model:model,work:working ? .submission : created != nil ? (addFailure == nil ? nil : .openEditor) : !(name + purpose).isEmpty ? .form : members.isEmpty ? nil : .openEditor))
            .onChange(of:kind) { if $0 == .public { encrypted = false;encryptionTurnedOff = false } }
            .onChange(of:model.serverPolicy) { if $0.encryptionDisabled,!working { turnOffEncryption() } }
            .onChange(of:encrypted) { if $0 { encryptionTurnedOff = false;keepOnlyPeopleWithKeys() } else { membersNotice = nil } }
            .confirmationDialog(reviewed?.people.isEmpty == true ? "Create this channel without the people you chose?" : "Create this channel and add people?",isPresented:$confirming,titleVisibility:.visible,presenting:reviewed) { value in
                Button(value.people.isEmpty ? "Create without them" : "Create and add people") { submit(value) }
                Button("Cancel",role:.cancel) { }
            } message: { Text(confirmation($0)) }
            .onChange(of:model.accountGeneration) { if $0 != epoch { task?.cancel();dismiss() } }
            .onChange(of:model.connected) { if !$0 { task?.cancel();dismiss() } }
            // Once the channel exists, a lock only stops the invitation, which then reports itself.
            .onChange(of:model.encryptionUnlocked) { if !$0 && encrypted && created == nil { task?.cancel();if working { dismiss() } else { turnOffEncryption() } } }
            .sheet(isPresented:$showRecovery) { NativePendingChannelActionsView(model:model) }
            // The warning can be settled in Pending actions, opened from here.
            .onChange(of:model.pendingEncryptedCreations.isEmpty) { if $0,!working,creationNeedsCheck,uncheckedWasEncrypted { creationNeedsCheck = false;error = nil } }
            .interactiveDismissDisabled(working)
    }
    private func keepOnlyPeopleWithKeys() {
        let removed = people.filter { members.contains($0.user_id) && !model.canAddDuringCreation(encrypted:true,to:$0) }
        guard !removed.isEmpty else { return }
        members.subtract(removed.map(\.user_id))
        membersNotice = NativeLocalizedStrings.object("Removed because they have not set up Chat encryption: %@",removed.map { model.displayName($0) }.joined(separator:", "))
    }
    /// The channel must not become a plain one behind an open review.
    private func turnOffEncryption() {
        guard encrypted,created == nil else { return }
        encrypted = false;confirming = false;encryptionTurnedOff = true
    }
    private func confirmation(_ value:Submission) -> String {
        let people = value.people.isEmpty ? peopleNotAdded : NativeLocalizedStrings.object("These people will be added and may be notified: %@",value.people.map { model.displayName($0) }.joined(separator:", "))
        return [value.encrypted ? NativeLocalizedStrings.text("This channel will be encrypted.") : nil,people].compactMap { $0 }.joined(separator:" ")
    }
    private func review() {
        let value = Submission(name:name,purpose:purpose,kind:kind,encrypted:encrypted,people:selectedPeople)
        if value.people.isEmpty,peopleNotAdded == nil { submit(value) } else { reviewed = value;confirming = true }
    }
    private func submit(_ value:Submission) {
        guard epoch == model.accountGeneration,!working else { return };working = true;error = nil
        let requestedName = value.name,requestedPurpose = value.purpose,requestedKind = value.kind,requestedEncryption = value.encrypted,adding = value.people
        task = Task { @MainActor in
            defer { working = false }
            do {
                guard epoch == model.accountGeneration else { throw CancellationError() }
                let channel = try await model.createChannel(name:requestedName,purpose:requestedPurpose,kind:requestedKind,encrypted:requestedEncryption,opening:opensChannel)
                onCreated?(channel)
                try Task.checkCancellation()
                if !adding.isEmpty {
                    created = channel
                    do { try await model.addPeople(adding,to:channel) } catch { addFailure = model.addingFailure(error);return }
                }
                dismiss()
            } catch is CancellationError { dismiss() }
            catch {
                uncheckedWasEncrypted = requestedEncryption
                creationNeedsCheck = requestedEncryption ? !model.pendingEncryptedCreations.isEmpty : error is ChatChannelCreatedError || error is ChatChannelCreationUnconfirmedError
                self.error = error.localizedDescription
            }
        }
    }
}

struct NativeAddMembersView: View {
    @ObservedObject var model:NativeChatPreviewModel
    let channel:ChatChannel
    let existing:Set<Int64>
    @State private var epoch:Int
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selected:Set<Int64> = []
    @State private var snapshot:ChatChannelInvitationSnapshot?
    @State private var working = false
    @State private var loading = false
    @State private var error:String?
    @State private var task:Task<Void,Never>?
    @State private var showRecovery = false
    @State private var hidesHistory = false
    @State private var historyArchived = false
    @State private var confirming = false
    @FocusState private var searchingPeople:Bool
    init(model:NativeChatPreviewModel,channel:ChatChannel,existing:Set<Int64>) {
        self.model = model;self.channel = channel;self.existing = existing;_epoch = State(initialValue:model.accountGeneration)
    }
#if DEBUG
    private var renderingSnapshot = false
    static func renderFixture(model:NativeChatPreviewModel,snapshot:ChatChannelInvitationSnapshot,selected:Set<Int64>,error:String?) -> Self {
        var view = Self(model:model,channel:snapshot.channel,existing:snapshot.members)
        view._snapshot = State(initialValue:snapshot);view._selected = State(initialValue:selected);view._error = State(initialValue:error);view.renderingSnapshot = true
        return view
    }
#endif
    private var people:[ChatUser] { people(matching:query) }
    private func people(matching query:String) -> [ChatUser] {
        (snapshot?.users ?? []).filter { $0.canStartConversation && !(snapshot?.members ?? existing).contains($0.user_id) && ChatNameFormat.matches($0,query:query) }
            .sorted { model.displayName($0).localizedCaseInsensitiveCompare(model.displayName($1)) == .orderedAscending }
    }
    private var needsReview:Bool { model.pendingInvitations[channel.id] != nil || model.invitationRecoveryError != nil }
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            VStack(alignment:.leading,spacing:2) { Text("Add people").nativeDialogTitle();Text(model.title(channel)).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            if channel.encrypted { Text("Only people who have set up Chat encryption can be added.").font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true) }
            NativeWaitingNotificationNotice(model:model).padding(.horizontal,-20)
            TextField("Find a person",text:$query).textFieldStyle(.nativeDialog).accessibilityLabel("Find a person").focused($searchingPeople)
            ScrollView {
                LazyVStack(spacing:4) {
                    if loading { ProgressView("Loading people…").padding(20) }
                    ForEach(people,id:\.user_id) { user in
                        let eligible = !channel.encrypted || ChatEncryptedChannelInvitation.hasUsablePublicKey(user)
                        HStack(spacing:10) {
                        Toggle(isOn:Binding(get:{ selected.contains(user.user_id) },set:{ if $0 { selected.insert(user.user_id) } else { selected.remove(user.user_id) } })) {
                            HStack(spacing:10) {
                                NativeUserAvatar(avatars:model.avatars,user:user,name:model.displayName(user),size:32)
                                VStack(alignment:.leading,spacing:3) {
                                    Text(model.displayName(user)).fontWeight(.medium)
                                    if let extra = model.additionalName(user) { Text(extra).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                                    if !eligible { Text("Needs Chat encryption keys").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                                }
                                Spacer()
                            }.padding(.vertical,5)
                        }.toggleStyle(.checkbox).disabled(!eligible || working || loading)
                        if !eligible { NativeEncryptionReminderButton(model:model,user:user).disabled(working || loading) }
                        }
                            .padding(.horizontal,10).background(selected.contains(user.user_id) ? NativeChatColors.selected : Color.clear).clipShape(RoundedRectangle(cornerRadius:8))
                    }
                    if !loading,people.isEmpty { Text("No matching people").foregroundColor(NativeChatColors.muted).padding(20) }
                }.padding(8)
            }.frame(maxHeight:.infinity).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:10))
            if model.offersHistoryHiding(channel) || hidesHistory {
                NativeHistoryHidingToggle(model:model,channelID:channel.id,isOn:$hidesHistory,review:{ showRecovery = true })
            }
            if channel.encrypted,!hidesHistory,!historyArchived { Text("New members can read earlier messages in this encrypted channel.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true) }
            if historyArchived,error == nil,!needsReview { Text("Earlier messages are now archived. You can add people.").font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true) }
            if needsReview,!working { HStack { Text("An invitation needs review.").font(.nativeInterface).foregroundColor(NativeChatColors.warning);Spacer();Button("Pending actions") { showRecovery = true } } }
            if let error { Text(error).foregroundColor(NativeChatColors.warning).font(.nativeInterface).fixedSize(horizontal:false,vertical:true) }
            HStack {
                Button("Refresh people") { load() }.buttonStyle(NativeDialogButtonStyle()).disabled(loading || working || model.channelManagementBusy)
                Text("\(selected.count) selected").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                Spacer();Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(working ? "Adding…" : "Add people") { if hidesHistory { confirming = true } else { submit() } }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(searchingPeople ? nil : .defaultAction)
                    .disabled(selected.isEmpty || snapshot == nil || loading || needsReview || !model.canInviteMembers(channel) || hidesHistory && !model.offersHistoryHiding(channel))
            }
        }.padding(20).frame(width:540,height:600).disabled(working)
            .modifier(NativeHistoryHidingConfirmation(isPresented:$confirming,action:submit))
            .modifier(NativeUnfinishedWorkTracking(model:model,work:working ? .submission : selected.isEmpty ? nil : .openEditor))
            .background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .onAppear { load() }.onDisappear { task?.cancel() }
            .onChange(of:model.accountGeneration) { if $0 != epoch { dismiss() } }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.encryptionUnlocked) { if channel.encrypted && !$0 { task?.cancel();dismiss() } }
            // An archive confirmed later in Pending actions must not be repeated for this invitation.
            .onChange(of:model.pendingHistoryArchives[channel.id] != nil) { pending in
                guard !pending,hidesHistory,!working,epoch == model.accountGeneration,model.channelActionRecoveryError == nil,let confirmed = model.historyArchiveOutcomes[channel.id] else { return }
                error = nil
                // After a refusal, or when the person cleared the warning, the history still has to be archived.
                if confirmed { hidesHistory = false;historyArchived = true }
            }
            .sheet(isPresented:$showRecovery) { NativePendingChannelActionsView(model:model) }
            .interactiveDismissDisabled(working)
    }
    private func load() {
#if DEBUG
        if renderingSnapshot { return }
#endif
        guard !loading,!working else { return };loading = true;snapshot = nil;error = nil
        task = Task { @MainActor in
            defer { loading = false }
            do {
                let value = try await model.invitationSnapshot(channelID:channel.id);try Task.checkCancellation()
                guard value.accountGeneration == epoch else { throw CancellationError() }
                guard channel.sameInvitationScope(as:value.channel),channel.name == value.channel.name else { throw ChatTransferError(interfaceKey:"This channel changed. Close this window and reopen Add people to review it.") }
                snapshot = value
                // The ticks stay, except for people who can no longer be added.
                selected.formIntersection(people(matching:"").filter { !channel.encrypted || ChatEncryptedChannelInvitation.hasUsablePublicKey($0) }.map(\.user_id))
            }
            catch is CancellationError { dismiss() }
            catch { self.error = error.localizedDescription }
        }
    }
    private func submit() {
        guard let snapshot,!working,!loading else { return };working = true;error = nil
        if hidesHistory { historyArchived = false }
        let ids = selected,hides = hidesHistory
        task = Task { @MainActor in
            defer { working = false }
            do {
                if hides { try await model.archiveThenInvite(ids,channelID:channel.id,reviewed:snapshot) }
                else { try await model.inviteMembers(ids,channelID:channel.id,reviewed:snapshot) }
                try Task.checkCancellation();dismiss()
            }
            catch is CancellationError { dismiss() }
            catch let archived as ChatHistoryArchivedError { hidesHistory = false;historyArchived = true;self.error = archived.localizedDescription }
            catch { self.error = error.localizedDescription }
        }
    }
}
