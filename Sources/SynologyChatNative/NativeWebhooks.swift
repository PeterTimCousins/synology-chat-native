import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct NativeWebhooksView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var catalogue: ChatWebhookCatalogue?
    @State private var snapshot: ChatWebhookSnapshot?
    @State private var draft = ChatWebhookDraft()
    @State private var kind: ChatWebhookKind = .incoming
    @State private var failure: String?
    @State private var busy = false
    /// This window's own change is running, so its record is not an earlier action.
    @State private var changing = false
    @State private var reveal = false
    @State private var confirm: String?
    @State private var reviewedAction:ChatWebhookActionIntent?
    @State private var photo: Data?
    @State private var chosenPhoto: Data?
    @State private var choosesPhoto = false
    @State private var chosenEmoji: ChatReactionKind?
    @State private var choosesEmoji = false
    @State private var createsChannel = false
    @State private var epoch = -1
    @State private var task: Task<Void, Never>?
    #if DEBUG
    static func renderFixture(model: NativeChatPreviewModel, kind: ChatWebhookKind, snapshot: ChatWebhookSnapshot? = nil, emoji: ChatReactionKind? = nil) -> Self {
        var view = Self(model: model); view._kind = State(initialValue: kind); view._snapshot = State(initialValue: snapshot); view._chosenEmoji = State(initialValue: emoji)
        if let snapshot { view._draft = State(initialValue: view.initialDraft(snapshot.detail, kind: kind)) }
        return view
    }
    #endif
    static func isEdited(_ draft: ChatWebhookDraft, from original: ChatWebhookDraft, photo: Data?, emoji: ChatReactionKind?) -> Bool {
        draft != original || photo != nil || emoji != nil
    }
    private var hasUnsavedChanges: Bool {
        guard let snapshot else { return false }
        return Self.isEdited(draft, from: initialDraft(snapshot.detail, kind: snapshot.kind), photo: chosenPhoto, emoji: chosenEmoji)
    }
    /// The ways out of the editor. Each asks first when something has not been saved.
    private enum Leave: String { case back, done, refresh }
    private func requestLeave(_ leave: Leave) {
        if hasUnsavedChanges { confirm = leave.rawValue } else { self.leave(leave) }
    }
    private func leave(_ leave: Leave) {
        switch leave {
        case .done: dismiss()
        case .back: snapshot = nil; reveal = false; chosenPhoto = nil; chosenEmoji = nil; run { catalogue = try await model.loadWebhooks() }
        case .refresh: run { if let s = snapshot { accept(try await model.loadWebhook(s.detail.user_id, kind: s.kind)) } else { catalogue = try await model.loadWebhooks() } }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(snapshot == nil ? "Integrations" : "Edit integration").nativeDialogTitle()
                Spacer()
                NativeRefreshButton { requestLeave(.refresh) }.disabled(busy)
                NativeCloseButton { requestLeave(.done) }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            NativeWaitingNotificationNotice(model: model)
            if let recoveryError = model.webhookRecoveryError {
                Text(recoveryError).font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true)
                Button("Refresh saved action state") { run { try model.refreshWebhookRecovery();catalogue = try await model.loadWebhooks() } }.disabled(busy)
            }
            if !model.pendingWebhookActions.isEmpty, !changing {
                VStack(alignment:.leading,spacing:10) {
                    Text("Unconfirmed integration actions").font(.nativeHeading)
                    Text("These actions are remembered after restart and will not be repeated automatically. Check the server outcome before allowing another attempt.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    ForEach(Array(model.pendingWebhookActions.values).sorted { $0.id < $1.id }) { record in
                        HStack {
                            Text(recoveryLabel(record)).font(.nativeInterface)
                            Spacer()
                            Button("Review outcome…") { reviewedAction = record;confirm = "recover" }.disabled(busy || model.webhookRecoveryError != nil)
                        }
                    }
                }.padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
            }
            if let snapshot { editor(snapshot) }
            else {
                Picker("Integration type", selection: $kind) { ForEach(ChatWebhookKind.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
                Text(LocalizedStringKey(introduction)).font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                if let catalogue {
                    let entries = catalogue.listed(kind)
                    if entries.isEmpty { Text("No \(kind.noun)s").padding(.vertical, 20) }
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(entries) { entry in
                                NativeWebhookRow(model: model, entry: entry, catalogue: catalogue) { run { accept(try await model.loadWebhook(entry.id, kind: kind)) } }
                            }
                        }
                    }.frame(minHeight: CGFloat(min(entries.count, 3)) * 92, maxHeight: 290)
                    Button("New \(kind.noun)…") { confirm = "create" }.disabled(!catalogue.canCreate || model.webhookRecoveryError != nil || model.uncertainWebhookCreates.contains(kind))
                    if !changing, model.uncertainWebhookCreates.contains(kind) { Text("An earlier creation is unconfirmed. Inspect integrations in the official client before creating another.").foregroundColor(NativeChatColors.warning) }
                    NativeIntegratedAppsView(model: model)
                }
            }
            if busy { ProgressView("Checking integration…") }
            if let failure { Text(failure).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
        }
        .padding(20).frame(width: 640).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
        .interactiveDismissDisabled(busy || hasUnsavedChanges)
        .modifier(NativeUnfinishedWorkTracking(model: model, work: hasUnsavedChanges ? .form : busy ? .submission : nil))
        // Kept on the window, because the button above goes away or turns off while a channel is being made.
        .sheet(isPresented: $createsChannel) {
            NativeCreateChannelView(model: model, allowsEncryption: false, opensChannel: false) { use($0) }
        }
        .confirmationDialog(dialogTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible,presenting:confirm) { action in
            if let leaving = Leave(rawValue: action) {
                Button("Discard changes", role: .destructive) { confirm = nil; leave(leaving) }
                Button("Keep editing", role: .cancel) { confirm = nil }
            } else {
            Button(action == "recover" ? "Mark reviewed" : action == "delete" ? "Remove integration" : action == "rotate" ? "Replace token" : action == "create" ? "Create disabled integration" : "Save changes", role: action == "delete" || action == "rotate" ? .destructive : nil) { confirm = nil; perform(action) }
            Button("Cancel", role: .cancel) { confirm = nil }
            }
        } message: { _ in Text(dialogMessage) }
        .fileImporter(isPresented: $choosesPhoto, allowedContentTypes: [.image]) { result in
            run {
                let photo = try NativeProfilePhoto.render(await NativeProfilePhoto.loadInBackground(result.get()))
                try Task.checkCancellation(); chosenPhoto = photo; chosenEmoji = nil
            }
        }
        .task(id: photoKey) {
            photo = nil
            if let snapshot, let data = await model.webhookPhoto(snapshot), !Task.isCancelled { photo = data }
        }
        .onAppear { epoch = model.accountGeneration; model.conversationLibraryVisible = true; run { catalogue = try await model.loadWebhooks() } }
        .onDisappear { task?.cancel(); model.conversationLibraryVisible = false }
        .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
        .onChange(of: model.connected) { if !$0 { dismiss() } }
    }
    private func editor(_ value: ChatWebhookSnapshot) -> some View {
        let uncertain = model.webhookRecoveryError != nil || !changing && model.uncertainWebhookIDs.contains(value.detail.user_id)
        return VStack(alignment: .leading, spacing: 12) {
            Text("\(value.kind.noun.prefix(1).uppercased() + value.kind.noun.dropFirst()) · ID \(value.detail.user_id)").foregroundColor(NativeChatColors.muted)
            HStack(spacing: 12) {
                Group {
                    if let chosenEmoji { Text(chosenEmoji.emoji).font(.system(size: 28)) }
                    else if let data = chosenPhoto ?? photo, let image = NSImage(data: data) { Image(nsImage: image).resizable().interpolation(.high).scaledToFill() }
                    else { Image(systemName: "app.badge").foregroundColor(NativeChatColors.muted) }
                }.frame(width: 40, height: 40).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .ignore).accessibilityLabel(chosenEmoji.map { Text($0.displayName) } ?? Text(chosenPhoto == nil ? "Integration photo" : "Cropped photo preview"))
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Button(chosenPhoto == nil ? "Choose photo…" : "Choose another photo…") { choosesPhoto = true }.disabled(uncertain)
                        Button("Choose emoji…") { choosesEmoji = true }.disabled(uncertain)
                            .popover(isPresented: $choosesEmoji) {
                                NativeReactionPicker(title: "Choose an emoji", preferences: model.emojiPreferences) { kind in
                                    chosenEmoji = kind; chosenPhoto = nil; choosesEmoji = false
                                }
                            }
                    }
                    if chosenPhoto != nil || chosenEmoji != nil {
                        HStack(spacing: 12) {
                            Button("Save photo") { savePhoto(original: value) }.disabled(uncertain || draft != initialDraft(value.detail, kind: value.kind))
                            Button("Discard selected photo") { chosenPhoto = nil; chosenEmoji = nil }
                        }
                    }
                }
            }
            if chosenPhoto != nil || chosenEmoji != nil, draft != initialDraft(value.detail, kind: value.kind) { Text("Save your other changes before saving the photo.").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            labeled("Integration name") { TextField("Integration name", text: $draft.nickname) }
            Toggle("Enabled", isOn: $draft.enabled)
            if value.kind.usesChannel { Picker("Conversation or channel", selection: $draft.channelID) {
                Text(value.kind == .outgoing ? "Any channel" : "Choose a conversation").tag(Int64(0))
                if draft.channelID != 0 && !value.catalogue.channels.contains(where: { $0.id == draft.channelID }) { Text("Unavailable channel \(draft.channelID)").tag(draft.channelID) }
                ForEach(value.catalogue.channels) { Text(model.title($0)).tag($0.id) }
            }
                if model.channelPermissions?.allows("channel_create") == true {
                    Button("Create a new channel…") { createsChannel = true }.disabled(!model.canCreateNamedChannel)
                }
            }
            if value.kind == .outgoing {
                labeled("Trigger words") { TextField("Trigger words", text: $draft.triggerWord) }
                callbackField("HTTP or HTTPS callback URL")
                Text("Any channel requires a trigger word. An enabled outgoing webhook forwards matching messages to this callback.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
            if value.kind == .slash {
                labeled("Command name, without the slash") { TextField("Command name, without the slash", text: $draft.command) }
                callbackField("HTTP or HTTPS callback URL")
                labeled("Usage hint (optional)") { TextField("Usage hint (optional)", text: $draft.usage) }
                labeled("Description (optional)") { TextField("Description (optional)", text: $draft.summary) }
                Text("People run this by typing / and the command name. Its text is sent to this callback, so enable only a destination you trust.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            }
            if value.kind == .chatbot {
                Toggle("Hide from the bot list", isOn: $draft.hidden)
                labeled("Purpose (optional)") { TextField("Purpose (optional)", text: $draft.purpose) }
                labeled("Welcome message") { TextField("Welcome message", text: $draft.welcomeNote) }
                callbackField("HTTP or HTTPS callback URL (optional)")
                Text("Messages people send to this chatbot are forwarded to the callback. The incoming URL lets your service reply.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            }
            if !uncertain, let token = value.detail.token {
                secretField("Token", value: token.reveal())
                if value.kind.externalMethod != nil, let url = try? model.webhookIncomingURL(value) {
                    secretField("Incoming URL", value: url)
                    if model.connectedThroughQuickConnect { Text("This address follows your QuickConnect connection of this moment. A service outside your network needs your NAS’s own public address instead.").font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
                }
                Toggle("Reveal credentials and callback", isOn: $reveal)
                Text("Anyone with the token or incoming URL can use this integration. Copy only to a service you trust.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            }
            if uncertain { Text("An operation is unconfirmed. Refresh to inspect the server before further changes.").foregroundColor(NativeChatColors.warning) }
            HStack {
                Button("Back") { requestLeave(.back) }
                Button("Remove…", role: .destructive) { confirm = "delete" }.disabled(uncertain)
                Button("Replace token…") { confirm = "rotate" }.disabled(uncertain || value.detail.token == nil)
                Spacer()
                Button("Save…") { confirm = "save" }.disabled(uncertain || draft.normalized == ChatWebhookDraft(value.detail))
            }
        }.textFieldStyle(.nativeDialog).disabled(busy)
    }
    private func callbackField(_ title: LocalizedStringKey) -> some View {
        labeled(title) { if reveal { TextField(title, text: $draft.callbackURL) } else { SecureField(title, text: $draft.callbackURL) } }
    }
    /// Keeps a field's name visible after it has been filled in.
    private func labeled<Field: View>(_ title: LocalizedStringKey, @ViewBuilder _ field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.nativeDetail).foregroundColor(NativeChatColors.muted).accessibilityHidden(true)
            field()
        }
    }
    private var introduction: String {
        switch kind {
        case .incoming: return "External services can post to a chosen conversation using a secret URL."
        case .outgoing: return "Matching messages can be forwarded to an external callback. Enable only a destination you trust."
        case .slash: return "People can run a slash command in any unencrypted conversation. The command text is sent to an external callback."
        case .chatbot: return "People can talk to a chatbot in its own conversation. Your service receives their messages and can reply."
        }
    }
    private func secretField(_ title: String, value: String) -> some View {
        HStack {
            Group { if reveal { TextField(title, text: .constant(value)) } else { SecureField(title, text: .constant(value)) } }.accessibilityLabel(title)
            Button("Copy \(title.prefix(1).lowercased() + title.dropFirst())") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }.disabled(busy)
        }
    }
    private func recoveryLabel(_ record:ChatWebhookActionIntent)->String {
        let operation:String
        switch record.operation { case .create:operation = "Creation";case .edit:operation = "Settings change";case .rotate:operation = "Token replacement";case .remove:operation = "Removal" }
        return operation + " · " + record.kind.noun + (record.webhookID.map { " · ID \($0)" } ?? " · ID not confirmed")
    }
    private var dialogTitle: String { switch confirm { case "back", "done", "refresh": return NativeLocalizedStrings.text("Discard unsaved integration changes?");case "recover": return "Mark this integration action as reviewed?";case "create": return "Create a disabled \(kind.noun)?"; case "rotate": return "Replace this integration’s token?"; case "delete": return "Remove this integration?"; default: return "Save integration changes?" } }
    /// Replacing the token or reviewing an action also reloads the form.
    private var dialogMessage: String {
        let discards = NativeLocalizedStrings.text("Your unsaved changes to this integration will be discarded.")
        if confirm.flatMap(Leave.init(rawValue:)) != nil { return discards }
        return (confirm == "recover" || confirm == "rotate") && hasUnsavedChanges ? actionMessage + "\n\n" + discards : actionMessage
    }
    private var actionMessage: String { switch confirm { case "recover": return "Check the integration list and its current settings first. If another copy of the app is still handling the action, let it finish. This clears only the local retry guard; it will not create, resend, rotate or remove anything. A later manual attempt could duplicate an earlier creation or replace a token again."; case "create": return "A disabled integration will be created on the server. Configure it before enabling it. Cancelling this confirmation creates nothing."; case "rotate": return "The previous token and incoming URL will stop working. Update any external services that use them."; case "delete": return "This stops the integration. Existing messages remain."; default: return draft.enabled ? "The integration will be enabled with these settings. Messages or commands may be forwarded to the configured service." : "The integration will remain disabled with these settings." } }
    private func accept(_ value: ChatWebhookSnapshot) { snapshot = value; catalogue = value.catalogue; draft = initialDraft(value.detail, kind: value.kind); reveal = false; chosenPhoto = nil; chosenEmoji = nil }
    /// Selects a channel made from this form without saving the integration or losing other edits.
    private func use(_ channel: ChatChannel) {
        guard let current = snapshot else { return }
        snapshot = current.adding(channel); draft.channelID = channel.id
    }
    private func initialDraft(_ value: ChatWebhookDetail, kind: ChatWebhookKind) -> ChatWebhookDraft {
        var draft = ChatWebhookDraft(value)
        if kind == .chatbot, draft.welcomeNote.isEmpty { draft.welcomeNote = NativeLocalizedStrings.text("Hello! How can I help you?") }
        return draft
    }
    private var photoKey: String { snapshot.map { "\($0.detail.user_id):\($0.photoVersion)" } ?? "" }
    private func savePhoto(original: ChatWebhookSnapshot) {
        let emoji = chosenEmoji, png = chosenPhoto
        run(changing: true) {
            if let emoji { accept(try await model.saveWebhookEmojiPhoto(emoji, original: original)) }
            else if let png { accept(try await model.saveWebhookPhoto(png, original: original)) }
        }
    }
    private func perform(_ action: String?) {
        let recovery = reviewedAction;reviewedAction = nil
        run(changing: action != "recover") {
            switch action {
            case "recover": if let recovery { catalogue = try await model.acknowledgeWebhookOutcome(recovery);snapshot = nil;reveal = false }
            case "create": if let catalogue { accept(try await model.createWebhook(kind: kind, original: catalogue)) }
            case "save": if let snapshot {
                // A photo is saved separately, so one that is waiting stays chosen.
                let photo = chosenPhoto, emoji = chosenEmoji
                accept(try await model.saveWebhook(draft, original: snapshot)); chosenPhoto = photo; chosenEmoji = emoji
            }
            case "rotate": if let snapshot { accept(try await model.rotateWebhook(snapshot)) }
            case "delete": if let snapshot { catalogue = try await model.removeWebhook(snapshot); self.snapshot = nil; reveal = false }
            default: break
            }
        }
    }
    private func run(changing: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }; busy = true; self.changing = changing; failure = nil; reveal = false
        task = Task { @MainActor in
            defer { busy = false; self.changing = false }
            do { try await action() } catch is CancellationError { }
            catch {
                failure = error.localizedDescription
                // The typed changes stay, compared with what the server has now.
                if let current = (error as? ChatWebhookFailure)?.current { snapshot = current; catalogue = current.catalogue }
            }
        }
    }
}
