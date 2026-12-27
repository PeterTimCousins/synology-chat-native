import SwiftUI

struct NativeChannelPromotionView: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channelID: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: ChatChannelPromotionSnapshot?
    @State private var draft = ChatChannelPromotionDraft()
    @State private var reviewing = false
    @State private var busy = false
    @State private var error: String?
    @State private var result: ChatChannel?
    @State private var addFailure: String?
    @State private var task: Task<Void, Never>?
    @State private var epoch = -1
    @State private var clearing:ChatChannelPromotionIntent?
    #if DEBUG
    static func renderFixture(model: NativeChatPreviewModel, snapshot: ChatChannelPromotionSnapshot, draft: ChatChannelPromotionDraft, reviewing: Bool) -> Self {
        var view = Self(model: model, channelID: snapshot.channel.id)
        view._snapshot = State(initialValue: snapshot); view._draft = State(initialValue: draft); view._reviewing = State(initialValue: reviewing)
        return view
    }
    #endif
    /// This window's own request is running, so its record is not an earlier attempt.
    @State private var converting = false
    private var pending: ChatChannelPromotionAttempt? { converting ? nil : model.pendingPromotions[channelID] }
    private var unfinishedWork: NativeUnfinishedWork? {
        guard result == nil else { return nil }
        if busy, reviewing { return .submission }
        return draft.name.isEmpty && draft.purpose.isEmpty && draft.addedMemberIDs.isEmpty ? nil : .form
    }
    private var needsNewEncryptedChannel: Bool { snapshot?.channel.encrypted == true && draft.mode == .newChannel }
    private var modes: [ChatChannelPromotionMode] {
        ChatChannelPromotionMode.allCases.filter { $0 == .convert || snapshot?.channel.encrypted != true || !model.serverPolicy.encryptionDisabled }
    }
    private func candidates(_ snapshot: ChatChannelPromotionSnapshot) -> [ChatUser] {
        snapshot.users.filter { !snapshot.memberIDs.contains($0.user_id) && model.canAddDuringCreation(encrypted: false, to: $0) }
    }
    private func names(_ ids: Set<Int64>, _ snapshot: ChatChannelPromotionSnapshot) -> String {
        ids.map { id in snapshot.memberNames[id] ?? snapshot.users.first { $0.user_id == id }.map(model.displayName) ?? NativeLocalizedStrings.integer("User %lld", id) }.sorted().joined(separator: ", ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(result != nil ? "Private channel verified" : pending != nil ? "Check channel status" : "Convert to private channel").nativeDialogTitle()
                Spacer(); Button(result != nil ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            NativeWaitingNotificationNotice(model: model).padding(.horizontal, -20)
            if let result {
                Label(result.name, systemImage: "lock.fill").font(.nativeHeading).foregroundColor(NativeChatColors.text)
                if let addFailure { NativeAddPeopleFailure(model: model, channel: result, failure: addFailure) }
                else { Text("The channel details and members match your review.").foregroundColor(NativeChatColors.muted) }
                if result.id != channelID { Button("Open channel") { model.selectConversation(result.id); dismiss() } }
            } else if let pending {
                Text(pending.reviewedName.map { "A request was already sent for “" + $0 + "”. Checking status only reads the server; it never repeats creation or sends invitations." } ?? "An earlier conversion request needs checking. Status checking only reads the server; it never repeats creation or sends invitations.").fixedSize(horizontal:false,vertical:true)
                Text("Started " + model.formattedDate(Date(timeIntervalSince1970:pending.intent.createdAt))).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                if let id = pending.targetID { Text("Channel ID: \(id)").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                Button("Check status") { run(checkOnly: true) }
                Button("I checked the outcome; clear this warning…") { clearing = pending.intent }.disabled(model.promotionRecoveryError != nil)
            } else if let snapshot {
                if reviewing {
                    Text(draft.normalized.name).font(.nativeHeading)
                    if !draft.normalized.purpose.isEmpty { Text(draft.normalized.purpose).textSelection(.enabled) }
                    Text(draft.mode.detail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    TextField("Channel name", text: $draft.name).accessibilityLabel("Private channel name")
                    Text("Up to 64 characters. Use hyphens instead of spaces.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    if !draft.normalized.name.isEmpty, let validation = ChatNamedChannelInput.validationError(name: draft.normalized.name, purpose: draft.normalized.purpose) { Text(validation).foregroundColor(NativeChatColors.warning).font(.nativeInterface).fixedSize(horizontal: false, vertical: true) }
                    NativePurposeField(title: "Purpose (optional)", text: $draft.purpose, label: NativeLocalizedStrings.text("Private channel purpose"))
                    Picker("Message history", selection: $draft.mode) { ForEach(modes) { Text($0.title).tag($0) } }
                    Text(draft.mode.detail).font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Members (\(snapshot.memberIDs.count))").font(.nativeHeading)
                    ScrollView { VStack(alignment: .leading, spacing: 6) { ForEach(snapshot.memberIDs.sorted(), id: \.self) { id in Text(snapshot.memberNames[id] ?? "User \(id)").frame(maxWidth: .infinity, alignment: .leading) } } }.frame(maxHeight: 120)
                }
                let leftOut = model.peopleLeftOut(of: snapshot, mode: draft.mode)
                if !leftOut.isEmpty {
                    Text(NativeLocalizedStrings.object(snapshot.channel.encrypted ? "Won’t be added because their account is off or has no encryption keys: %@" : "Won’t be added because their account is off: %@", names(leftOut, snapshot)))
                        .font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true)
                }
                if reviewing, !draft.addedMemberIDs.isEmpty {
                    Text(NativeLocalizedStrings.object("Also adding: %@", names(draft.addedMemberIDs, snapshot))).fixedSize(horizontal: false, vertical: true)
                    if draft.mode == .convert { Text("The people you add can read this conversation’s earlier messages.").font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
                } else if !reviewing, model.channelPermissions?.allows("channel_invite") == true {
                    Text("Add more people (optional)").font(.nativeHeading)
                    NativePeoplePicker(model: model, people: candidates(snapshot), selected: $draft.addedMemberIDs, requiresKeys: snapshot.channel.encrypted, height: 130)
                }
                if needsNewEncryptedChannel, !converting, !model.pendingEncryptedCreations.isEmpty || model.encryptedCreationRecoveryError != nil {
                    Text("Encrypted channel creation needs review. Check Pending actions first.").font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true)
                }
                let cannotInvite = model.cannotAddPeople && !model.peopleToInvite(from: snapshot, draft: draft).isEmpty
                if cannotInvite { Text("Your account cannot add people to channels, so a new channel with these people cannot be created.").font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
                else { Text(draft.mode == .newChannel ? "These members will be invited to the new private channel and may receive a notification." : "The members above keep access. This action changes the existing conversation for everyone in it.").font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    if reviewing { Button("Back") { reviewing = false } }
                    Spacer()
                    Button(reviewing ? draft.mode.title : "Review change") { if reviewing { run(checkOnly: false) } else { reviewing = true } }
                        .disabled((try? draft.validate()) == nil || cannotInvite || !model.canPromoteConversation(snapshot.channel) || needsNewEncryptedChannel && !model.canCreateEncryptedChannel)
                }
            }
            if let failure = model.promotionRecoveryError {
                Text(failure).foregroundColor(NativeChatColors.warning).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                Button("Refresh saved conversion state") {
                    do {
                        try model.refreshPromotionRecovery(expectedGeneration:epoch);error = nil
                        if pending == nil,model.channels.contains(where:{ $0.id == channelID && $0.supportsPromotion }) { load() }
                    } catch { self.error = error.localizedDescription }
                }
            }
            if let error { Text(error).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            if busy { ProgressView(converting ? "Converting…" : "Checking conversation…") }
        }.padding(20).frame(width: 550).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text).nativeChatAppearance().tint(NativeChatColors.accent)
            .disabled(busy || model.channelManagementBusy).interactiveDismissDisabled(busy)
            .modifier(NativeUnfinishedWorkTracking(model: model, work: unfinishedWork))
            .onAppear { epoch = model.accountGeneration; if pending == nil,model.promotionRecoveryError == nil,snapshot == nil { load() } }
            .alert("Clear this conversion warning?",isPresented:Binding(get:{ clearing != nil },set:{ if !$0 { clearing = nil } })) {
                Button("Keep warning",role:.cancel) { clearing = nil }
                Button("I checked; clear warning") {
                    if let intent = clearing {
                        do { try model.acknowledgePromotionOutcome(intent,epoch:epoch);dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                    clearing = nil
                }
            } message: { Text("The conversion or new channel may already exist. Check the conversation and channel list first. This clears only the saved recovery record and sends no requests. Another attempt requires a separate review.") }
            .onDisappear { task?.cancel();clearing = nil }
            .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
            .onChange(of: model.serverPolicy) { if $0.encryptionDisabled, needsNewEncryptedChannel, !busy { draft.mode = .convert; reviewing = false } }
            .onChange(of: model.connected) { if !$0 { dismiss() } }
    }
    private func load() {
        guard epoch == model.accountGeneration else { return }
        let expected = epoch
        busy = true
        task = Task { @MainActor in
            defer { busy = false }
            do { try Task.checkCancellation();guard expected == model.accountGeneration else { throw CancellationError() };snapshot = try await model.loadPromotionSnapshot(channelID: channelID); try Task.checkCancellation() }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
    private func run(checkOnly: Bool) {
        guard !busy,epoch == model.accountGeneration else { return }; let expected = epoch;busy = true; converting = !checkOnly; error = nil
        let reviewed = draft
        task = Task { @MainActor in
            defer { busy = false; converting = false }
            do {
                try Task.checkCancellation();guard expected == model.accountGeneration else { throw CancellationError() }
                if checkOnly { result = try await model.checkPromotionStatus(channelID: channelID,expectedGeneration:expected) }
                else if let snapshot { let outcome = try await model.convertConversation(snapshot, draft: reviewed); addFailure = outcome.addFailure; result = outcome.channel }
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}
