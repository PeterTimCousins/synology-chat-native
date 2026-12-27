import SwiftUI

struct NativeNewConversationView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: ChatQuickSwitchSnapshot?
    @State private var query = ""
    @State private var selected: Set<Int64> = []
    @State private var working = false
    @State private var loading = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    @State private var confirm = false
    @State private var encrypted = false
    @State private var epoch = -1
    @State private var tooMany = false
    @State private var createsChannel = false
    @State private var madeChannel = false
    @State private var showsDeactivated = false
    @State private var keysNotice: String?
    @FocusState private var searchFocused: Bool
    #if DEBUG
    static func renderFixture(model:NativeChatPreviewModel,snapshot:ChatQuickSwitchSnapshot,selected:Set<Int64>,encrypted:Bool,showsDeactivated:Bool = false)->Self {
        var view = Self(model:model);view._showsDeactivated = State(initialValue:showsDeactivated);view._snapshot = State(initialValue:snapshot);view._selected = State(initialValue:selected);view._encrypted = State(initialValue:encrypted);return view
    }
    #endif
    private var people: [ChatUser] {
        (snapshot?.users ?? []).filter {
            $0.user_id != model.userID && $0.canStartConversation &&
            ChatNameFormat.matches($0,query:query)
        }.sorted { model.displayName($0).localizedCaseInsensitiveCompare(model.displayName($1)) == .orderedAscending }
    }
    private var selectedNames: String {
        (snapshot?.users ?? []).filter { selected.contains($0.user_id) }.map { model.displayName($0) }.sorted().joined(separator: ", ")
    }
    private var offersChannel:Bool { model.canCreateNamedChannel && model.channelPermissions?.allows("channel_invite") == true }
    private var selectedPeople:[ChatUser] { (snapshot?.users ?? []).filter { selected.contains($0.user_id) }.sorted { model.displayName($0).localizedCaseInsensitiveCompare(model.displayName($1)) == .orderedAscending } }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing:10) {
                Text("New conversation").nativeDialogTitle();Spacer()
                Button { load() } label:{ Image(systemName:"arrow.clockwise") }.buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Refresh people and conversations").help("Refresh people and conversations").disabled(loading || working)
            }
            NativeWaitingNotificationNotice(model:model).padding(.horizontal,-20)
            if showsDeactivated || snapshot?.deactivatedConversations().isEmpty == false {
                Picker("Show",selection:$showsDeactivated) {
                    Text("People").tag(false)
                    Text("Deactivated people").tag(true)
                }.pickerStyle(.segmented).labelsHidden().disabled(loading || working)
            }
            Text(showsDeactivated ? "Read earlier conversations with people whose accounts are deactivated. New messages cannot be sent." : "Choose people to talk with. Existing conversations open where you left off.").foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            if !showsDeactivated {
            if !model.serverPolicy.encryptionDisabled || encrypted {
            NativeEncryptionToggle(model:model,title:"Encrypted conversation",creatingChannel:false,isOn:$encrypted).toggleStyle(.checkbox).disabled(working || loading)
            if encrypted { Text("Everyone selected must have encryption keys. Existing encrypted conversations are reused.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true) }
            }
            }
            HStack(spacing:8) {
                Image(systemName:"magnifyingglass").foregroundColor(NativeChatColors.muted)
                TextField("Find a person",text:$query).textFieldStyle(.plain).accessibilityLabel("Find a person").focused($searchFocused)
            }.padding(10).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:8)).overlay(RoundedRectangle(cornerRadius:8).stroke(NativeChatColors.separator,lineWidth:1)).disabled(working)
            if !showsDeactivated {
            Group {
                if selectedPeople.isEmpty { HStack { Text("Select one or more people").font(.nativeDetail).foregroundColor(NativeChatColors.muted);Spacer() } }
                else {
                    ScrollView(.horizontal,showsIndicators:false) {
                        HStack(spacing:8) {
                            ForEach(selectedPeople,id:\.user_id) { user in
                                HStack(spacing:6) {
                                    NativeUserAvatar(avatars:model.avatars,user:user,name:model.displayName(user),size:22)
                                    Text(model.displayName(user)).font(.system(size:12,weight:.medium)).lineLimit(1).frame(maxWidth:150)
                                    Button { selected.remove(user.user_id);confirm = false } label:{ Image(systemName:"xmark").font(.system(size:10,weight:.bold)) }.buttonStyle(.plain).accessibilityLabel("Remove \(model.displayName(user)) from selected people")
                                }.padding(.horizontal,9).padding(.vertical,6).background(NativeChatColors.selected).clipShape(Capsule()).help(model.displayName(user))
                            }
                        }
                    }
                }
            }.frame(height:40).disabled(loading || working)
            }
            if let keysNotice,!showsDeactivated { Text(keysNotice).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }
            if loading { ProgressView("Loading people and conversations…") }
            if showsDeactivated { deactivatedList } else {
            List(people, id: \.user_id) { user in
                HStack(spacing: 10) {
                Toggle(isOn: Binding(get: { selected.contains(user.user_id) }, set: { value in
                    if value { selected.insert(user.user_id) } else { selected.remove(user.user_id) }
                })) {
                    HStack(spacing:10) {
                        NativeUserAvatar(avatars:model.avatars,user:user,name:model.displayName(user),size:34)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.displayName(user)).font(.system(size:14,weight:.medium))
                            if let username = model.additionalName(user) { Text(username).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                            if encrypted && !ChatEncryptedChannelInvitation.hasUsablePublicKey(user) { Label("Encryption is not set up",systemImage:"lock.slash").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                        }
                    }.padding(.vertical, 5).checkboxCentred()
                }.toggleStyle(.checkbox).disabled(encrypted && !ChatEncryptedChannelInvitation.hasUsablePublicKey(user))
                Spacer(minLength: 0)
                if encrypted && !ChatEncryptedChannelInvitation.hasUsablePublicKey(user) { NativeEncryptionReminderButton(model: model, user: user) }
                }
                    .listRowSeparator(.hidden).listRowInsets(EdgeInsets(top:4,leading:12,bottom:4,trailing:12)).listRowBackground(selected.contains(user.user_id) ? NativeChatColors.selected.opacity(0.55) : Color.clear)
            }.scrollContentBackground(.hidden).disabled(loading || working)
                .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay { if people.isEmpty && !loading { Text(query.isEmpty ? "No people available" : "No matching people").foregroundColor(NativeChatColors.muted).allowsHitTesting(false) } }
            }
            if let recovery = model.conversationStartRecoveryError { Text(recovery).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
            if !model.pendingConversationStarts.isEmpty,!working { NativePendingConversationStarts(model:model) }
            if encrypted,let failure = model.encryptedConversationRecoveryError { Text(failure).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
            if encrypted,!working,!model.pendingEncryptedConversationStarts.isEmpty { Text("An encrypted start needs review. Close this window and use Pending actions before trying again.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
            if selected.count > ChatConversationLimit.maximumPeers { Text(offersChannel ? "Conversations are limited to 9 people, including you. Create a private channel for a larger group." : "Conversations are limited to 9 people, including you. Choose fewer people to continue.").font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
            if snapshot?.isIncomplete == true { NativeIncompleteDestinationsNotice() }
            if let error { Text(error).font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
            Divider().overlay(NativeChatColors.separator)
            HStack {
                if !showsDeactivated { Text("\(selected.count) selected").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                Spacer()
                Button("Cancel") { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                if !showsDeactivated {
                Button(working ? "Opening…" : "Open conversation") { review() }.buttonStyle(NativeSendButtonStyle())
                    // Return ends a search. It must not start a conversation before the person has been picked.
                    .keyboardShortcut(searchFocused && !query.isEmpty ? nil : .defaultAction)
                    .disabled(selected.isEmpty || snapshot == nil || loading || working || !model.canInteract || model.channelManagementBusy || model.quickSwitcherBusy || encrypted && (!model.pendingEncryptedConversationStarts.isEmpty || model.encryptedConversationRecoveryError != nil))
                }
            }
        }.padding(20).frame(width: 540, height: 680).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .interactiveDismissDisabled(working)
            .modifier(NativeUnfinishedWorkTracking(model:model,work:working ? .submission : selected.isEmpty ? nil : .openEditor))
            .onAppear { epoch = model.accountGeneration; model.conversationLibraryVisible = true; searchFocused = true; load() }
            .onDisappear { task?.cancel(); model.conversationLibraryVisible = false }
            .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
            .onChange(of: model.connected) { if !$0 { dismiss() } }
            .onChange(of:encrypted) { _ in confirm = false;keysNotice = nil;if encrypted { keepOnlyPeopleWithKeys(snapshot?.users ?? []);reloadAfterKeyChange() } }
            .onChange(of:model.encryptionUnlocked) { if !$0 && encrypted && !createsChannel { confirm = false;task?.cancel();dismiss() } }
            .confirmationDialog(encrypted ? "Start an encrypted conversation?" : "Start a conversation?", isPresented: $confirm, titleVisibility: .visible) {
                Button(encrypted ? "Start encrypted conversation" : "Start conversation") { open() }
                Button("Cancel", role: .cancel) { }
            } message: { Text("Start a conversation with " + selectedNames + "? No message will be sent.") }
            .onChange(of:model.serverPolicy) { if $0.encryptionDisabled,!working { encrypted = false } }
            .alert("Too many people for a conversation",isPresented:$tooMany) {
                if offersChannel { Button("Create private channel…") { createsChannel = true } }
                Button("Cancel",role:.cancel) { }
            } message: {
                Text(offersChannel ? "Conversations are limited to 9 people, including you. You can create a private channel with the people you selected instead." : "Conversations are limited to 9 people, including you. Choose fewer people to continue.")
            }
            .sheet(isPresented:$createsChannel,onDismiss:{ if madeChannel { dismiss() } }) {
                NativeCreateChannelView(model:model,members:selected,encrypted:encrypted) { _ in madeChannel = true }
            }
    }
    /// These conversations already exist, so each row opens at once and nothing can be selected.
    private var deactivatedList: some View {
        let entries = snapshot?.deactivatedConversations(query: query, nameFormat: model.nameFormat) ?? []
        return List(entries) { entry in
            Button { open(entry) } label: {
                HStack(spacing: 10) {
                    NativeUserAvatar(avatars: model.avatars, user: entry.person, name: entry.title(in: model.nameFormat), size: 34).opacity(0.6)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: entry.title(in: model.nameFormat)).italic().font(.system(size: 14, weight: .medium))
                        if let person = entry.person, let username = model.additionalName(person) { Text(verbatim: username).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                    }
                    Spacer(minLength: 0)
                    if entry.encrypted { Image(systemName: "lock").foregroundColor(NativeChatColors.muted).accessibilityLabel("Encrypted conversation") }
                }.padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Opens the earlier conversation")
                .listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)).listRowBackground(Color.clear)
        }.scrollContentBackground(.hidden).disabled(loading || working || !model.canPresentQuickSwitcher)
            .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay { if entries.isEmpty && !loading { Text(query.isEmpty ? "No people available" : "No matching people").foregroundColor(NativeChatColors.muted).allowsHitTesting(false) } }
    }
    private func open(_ entry: ChatQuickSwitchEntry) {
        guard let snapshot, !working, !loading else { return }; working = true; error = nil
        task = Task { @MainActor in
            defer { working = false }
            do { if try await model.openQuickSwitch(entry, snapshot: snapshot) { dismiss() } }
            catch is CancellationError { dismiss() }
            catch { self.error = message(error) }
        }
    }
    private func review() {
        guard let snapshot, !selected.isEmpty, !working, !loading else { return }; error = nil
        guard selected.count <= ChatConversationLimit.maximumPeers else { tooMany = true; return }
        do {
            if encrypted {
                guard model.encryptionUnlocked else { throw ChatTransferError(interfaceKey:"Unlock encryption before starting an encrypted conversation.") }
                guard model.encryptedConversationRecoveryError == nil,model.pendingEncryptedConversationStarts.isEmpty else { throw ChatTransferError(interfaceKey:"Check Pending actions before starting another encrypted conversation.") }
                if try model.existingEncryptedConversation(members:selected.union([snapshot.ownerID]),snapshot:snapshot) != nil { open() }
                else { guard snapshot.canStartConversations else { throw ChatAPIError.connection };confirm = true }
                return
            }
            if try model.existingConversation(members: selected.union([snapshot.ownerID]), snapshot: snapshot) != nil { open() }
            else {
                guard snapshot.canStartConversations, model.conversationStartRecoveryError == nil else { throw ChatTransferError(interfaceKey: "New conversations are currently unavailable. Existing conversations can still open.") }
                let intent = ChatConversationStartIntent(members: selected.union([snapshot.ownerID]))
                guard model.pendingConversationStarts[intent.id] == nil else { throw ChatTransferError(interfaceKey: "This start needs verification. Refresh before trying again.") }
                confirm = true
            }
        } catch { self.error = message(error) }
    }
    private func open() {
        guard let snapshot else { return }; let peers = selected,isEncrypted = encrypted; working = true; error = nil
        task = Task { @MainActor in
            defer { working = false }
            do {
                if isEncrypted { try await model.startEncryptedConversation(with:peers,reviewed:snapshot) }
                else { try await model.startConversation(with:peers,reviewed:snapshot) }
                try Task.checkCancellation();dismiss()
            }
            catch is CancellationError { dismiss() }
            catch { self.error = message(error) }
        }
    }
    private func load() {
        guard !working, !loading else { return }; loading = true; error = nil;confirm = false
        task = Task { @MainActor in
            defer { loading = false }
            do {
                let result = try await model.loadQuickSwitcher(); try Task.checkCancellation()
                snapshot = result; selected.formIntersection(Set(result.users.filter { $0.canStartConversation && $0.user_id != result.ownerID }.map(\.user_id)))
                if encrypted { keepOnlyPeopleWithKeys(result.users) }
            } catch is CancellationError { }
            catch { self.error = message(error) }
        }
    }
    /// Setup or a reset inside this form replaces the account's key, so the people list read earlier can no longer start a conversation.
    private func reloadAfterKeyChange() {
        guard let snapshot, let key = model.encryptionKeyPair?.public_key,
              snapshot.users.first(where: { $0.user_id == snapshot.ownerID })?.user_props?.key_pair?.public_key != key else { return }
        load()
    }
    private func keepOnlyPeopleWithKeys(_ users: [ChatUser]) {
        let removed = users.filter { selected.contains($0.user_id) && !ChatEncryptedChannelInvitation.hasUsablePublicKey($0) }
        guard !removed.isEmpty else { return }
        selected.subtract(removed.map(\.user_id))
        keysNotice = NativeLocalizedStrings.object("Removed because they have not set up Chat encryption: %@", removed.map { model.displayName($0) }.sorted().joined(separator: ", "))
    }
    private func message(_ error: Error) -> String {
        (error as? ChatTransferError)?.errorDescription ?? (error as? ChatAPIError)?.errorDescription ?? (error as? ChatCryptoError)?.errorDescription ?? NativeLocalizedStrings.text("Could not verify the conversation. Refresh before trying again.")
    }
}

struct ChatConversationMember: Identifiable {
    let id: Int64
    let user: ChatUser?

    func name(_ format: ChatNameFormat) -> String {
        user.map { format.display($0) } ?? NativeLocalizedStrings.integer("User %lld", id)
    }

    func matches(_ query: String, format: ChatNameFormat) -> Bool {
        query.isEmpty || name(format).matchesName(query)
            || user.map { ChatNameFormat.matches($0, query: query) } == true
    }

    static func list(ids: Set<Int64>, directory: [ChatUser], format: ChatNameFormat) throws -> [Self] {
        var users = [Int64: ChatUser]()
        for user in directory where ids.contains(user.user_id) {
            guard users.updateValue(user, forKey: user.user_id) == nil else { throw ChatAPIError.invalidResponse }
        }
        guard ids.allSatisfy({ $0 > 0 }) else { throw ChatAPIError.invalidResponse }
        return ids.map { Self(id: $0, user: users[$0]) }.sorted { lhs, rhs in
            let order = lhs.name(format).localizedCaseInsensitiveCompare(rhs.name(format))
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }
}

struct NativeConversationMembersView: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channel: ChatChannel
    @State private var epoch:Int
    @Environment(\.dismiss) private var dismiss
    @State private var members: [ChatConversationMember] = []
    @State private var hasLoaded = false
    @State private var query = ""
    @State private var refreshID = UUID()
    private var visibleMembers: [ChatConversationMember] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return members.filter { $0.matches(search, format: model.nameFormat) }
    }
    @State private var loading = true
    @State private var error: String?
    @State private var showAddMembers = false
    @State private var showPendingInvitations = false
    @State private var pendingRemoval: ChatUser?
    @State private var showRemoval = false
    /// Why the server did not remove someone. The list is still correct, so it stays visible.
    @State private var removalRefusal: String?
    @State private var changing = false
    /// Leaves this window and opens the conversion form, for conversations that cannot take more people.
    private let onConvert: (() -> Void)?
    @State private var confirmsConversion = false

    init(model:NativeChatPreviewModel,channel:ChatChannel,onConvert:(() -> Void)? = nil) { self.model = model;self.channel = channel;self.onConvert = onConvert;_epoch = State(initialValue:model.accountGeneration) }
#if DEBUG
    static func renderFixture(model: NativeChatPreviewModel, channel: ChatChannel, removing user: ChatUser) -> Self {
        var view = Self(model: model, channel: channel)
        view._pendingRemoval = State(initialValue: user); view._showRemoval = State(initialValue: true)
        return view
    }
#endif

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Conversation members").nativeDialogTitle()
                    Text(model.title(channel)).foregroundColor(NativeChatColors.muted)
                }
                Spacer()
                Button { removalRefusal = nil; refreshID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Refresh conversation members").help("Refresh conversation members").disabled(loading || changing)
                NativeCloseButton { dismiss() }.keyboardShortcut(.cancelAction).disabled(changing)
            }
            if loading && !hasLoaded { ProgressView("Loading members…").frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let error {
                VStack(spacing: 12) {
                    Text(error).foregroundColor(NativeChatColors.warning)
                    Button("Try again") { refreshID = UUID() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if let removalRefusal { Text(removalRefusal).font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                Text(NativeLocalizedStrings.count("%lld members",Int64(members.count))).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                TextField("Find a person", text: $query).textFieldStyle(.nativeDialog)
                ScrollView {
                  LazyVStack(spacing: 0) {
                   if visibleMembers.isEmpty {
                        Text(query.isEmpty ? "No members listed." : "No matching people.")
                            .foregroundColor(NativeChatColors.muted).padding()
                   }
                   ForEach(visibleMembers) { member in
                    HStack {
                        if member.user != nil {
                            NativeUserIdentity(model: model, userID: member.id, size: 36, showsPresence: true)
                        } else {
                            Image(systemName: "person.crop.circle").font(.system(size: 30))
                                .frame(width: 36, height: 36).foregroundColor(NativeChatColors.muted).accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(member.name(model.nameFormat)).fontWeight(.medium).italic(member.user?.isAvailable == false)
                            if member.user?.isAvailable == false {
                                Text("Deactivated user").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                            }
                            if let user = member.user, let username = model.additionalName(user) {
                                Text(username).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                            }
                            if let user = member.user, channel.encrypted {
                                NativeMemberAccessRow(model: model, access: model.memberAccess, channel: channel, user: user, busy: loading || changing) { refreshID = UUID() }
                            }
                        }
                        Spacer()
                        if member.id == model.userID { Text("You").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                        if let user = member.user, model.canRemoveMember(user, channel: channel) {
                            Button("Remove", role: .destructive) { pendingRemoval = user; showRemoval = true }
                                .buttonStyle(.borderless).accessibilityLabel("Remove " + model.displayName(user)).disabled(loading || changing)
                        }
                    }.padding(.horizontal, 12).padding(.vertical, 10).accessibilityElement(children: .contain)
                   }
                  }
                }.background(NativeChatColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if !loading, model.pendingInvitations[channel.id] != nil || model.invitationRecoveryError != nil {
                Button("Review pending invitation") { showPendingInvitations = true }.disabled(changing)
            } else if !loading, error == nil, model.canInviteMembers(channel) {
                Button("Add people") { showAddMembers = true }.disabled(changing)
            } else if !loading, error == nil, let onConvert, channel.type == "anonymous", model.canPromoteConversation(channel) {
                Button("Add people…") { confirmsConversion = true }.disabled(changing)
                    .confirmationDialog("Convert this conversation to a channel?", isPresented: $confirmsConversion, titleVisibility: .visible) {
                        Button("Continue") { dismiss(); onConvert() }
                        Button("Cancel", role: .cancel) { }
                    } message: { Text("People can only be added to channels. You can review everything before anything changes.") }
            } else if !loading,channel.encrypted,!model.canRead(channel.id) {
                Text(model.unreadableReason(channel.id,whenLocked:NativeLocalizedStrings.text("Unlock this encrypted conversation to add people."))).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
        }.padding(20).frame(width: 460, height: 460).background(NativeChatColors.canvas)
            .foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .task(id: refreshID) {
                guard epoch == model.accountGeneration else { dismiss(); return }
                loading = true
                await model.refreshChannelPermissions()
                guard !Task.isCancelled else { return }
                await load()
            }
            .onChange(of:model.accountGeneration) { if $0 != epoch { pendingRemoval = nil;dismiss() } }
            .onChange(of: model.canListMembers(channel)) { if !$0 { pendingRemoval = nil; dismiss() } }
            .onReceive(model.memberListChanges) { channels in
                if channels.contains(channel.id), !changing, model.canListMembers(channel) { refreshID = UUID() }
            }
            .onReceive(model.$directory.dropFirst()) { updateProfiles($0) }
            .onChange(of: model.nameFormat) { _ in updateProfiles(model.directory) }
            .interactiveDismissDisabled(changing)
            .sheet(isPresented: $showAddMembers, onDismiss: { refreshID = UUID() }) {
                NativeAddMembersView(model: model, channel: channel, existing: Set(members.map(\.id)))
            }
            .sheet(isPresented:$showPendingInvitations,onDismiss:{ refreshID = UUID() }) { NativePendingChannelActionsView(model:model) }
            .alert("Remove member?", isPresented: $showRemoval, presenting: pendingRemoval) { user in
                Button("Cancel", role: .cancel) { pendingRemoval = nil }
                Button("Remove", role: .destructive) {
                    guard epoch == model.accountGeneration else { dismiss();return }
                    changing = true; removalRefusal = nil
                    Task {
                        defer { changing = false; pendingRemoval = nil }
                        do { try await model.removeMember(user.user_id, channelID: channel.id); refreshID = UUID() }
                        catch is CancellationError { dismiss() }
                        catch {
                            if let reason = ChatMemberRemoval.refusal(error) { removalRefusal = NativeLocalizedStrings.objects("%@ was not removed. %@", model.displayName(user), reason); return }
                            self.error = "Removal could not be confirmed. Refresh the member list before trying again."
                        }
                    }
                }
            } message: { user in Text("Remove \(model.displayName(user)) from \(model.title(channel))?") }
    }

    private func load() async {
        guard epoch == model.accountGeneration,model.connected else { return }
        loading = true; error = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let value = try await model.conversationMembers(channelID: channel.id)
            try Task.checkCancellation()
            guard epoch == model.accountGeneration else { throw CancellationError() }
            members = value
            hasLoaded = true
            if let pendingRemoval, !value.contains(where: { $0.id == pendingRemoval.user_id }) {
                self.pendingRemoval = nil
                showRemoval = false
            }
        }
        catch is CancellationError {
            if !Task.isCancelled {
                if epoch == model.accountGeneration && model.canListMembers(channel) { self.error = "Could not load the members of this conversation." }
                else { dismiss() }
            }
        }
        catch { if !Task.isCancelled { self.error = "Could not load the members of this conversation." } }
    }

    private func updateProfiles(_ directory: [ChatUser]) {
        guard hasLoaded, epoch == model.accountGeneration else { return }
        do {
            members = try ChatConversationMember.list(ids: Set(members.map(\.id)), directory: directory, format: model.nameFormat)
        } catch {
            self.error = "Could not load the members of this conversation."
        }
    }
}
