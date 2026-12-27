import SwiftUI

struct NativeEncryptionManagementView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject private var changes: ChatEncryptionChangeCoordinator
    @ObservedObject private var keyExport: NativeEncryptionKeyExport
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: ChatEncryptionManagementSnapshot?
    @State private var oldPassword = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var busy = false
    @State private var saving = false
    @State private var failure: String?
    @State private var notice: String?
    @State private var task: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?
    @State private var request = UUID()
    @State private var epoch = -1
    @State private var resetting = false
    @State private var resetReview: ChatEncryptionResetReview?
    @State private var showingResetReview = false
    @State private var showingRenewal = false
    @State private var offersKeyFile = false
    @State private var openedReset = false
    private let startInReset: Bool
    private var valid: Bool {
        guard let snapshot, model.encryptionChangeBlockReason == nil, !busy, !changes.busy, !keyExport.busy,
              changes.pending == nil, changes.recoveryError == nil,
              (8...64).contains(password.utf16.count), password.utf8.elementsEqual(confirmation.utf8) else { return false }
        if resetting { return snapshot.owner.isInitialized && snapshot.connectionID?.isEmpty == false }
        return !snapshot.owner.isInitialized || ((!oldPassword.isEmpty || model.encryptionUnlocked) && snapshot.connectionID?.isEmpty == false)
    }
    private var actionTitle: String {
        if resetting { return "Review reset…" }
        return snapshot?.owner.isInitialized == true ? "Change encryption password" : "Set up encryption"
    }
    init(model: NativeChatPreviewModel, startInReset: Bool = false) { self.startInReset = startInReset; self.model = model; self.changes = model.encryptionChanges; self.keyExport = model.encryptionKeyExport }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Encryption settings", systemImage: "lock.shield").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
                Spacer()
                NativeRefreshButton { run() }.disabled(busy || changes.busy || keyExport.busy)
                NativeCloseButton { clearPasswords(); dismiss() }.disabled(busy || changes.busy).keyboardShortcut(.cancelAction)
            }.nativeDialogBar()
            NativeWaitingNotificationNotice(model: model)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if busy || changes.busy { ProgressView(saving ? "Confirming encryption change…" : "Checking encryption status…") }
                    if let failure { Text(failure).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
                    if let error = changes.recoveryError { Text(error).foregroundColor(NativeChatColors.warning).font(.nativeInterface) }
                    if let notice { Label(notice, systemImage: "checkmark.shield").foregroundColor(NativeChatColors.success) }
                    if offersKeyFile, model.encryptionUnlocked {
                        NativeEncryptionKeyOffer(busy: keyExport.busy, save: saveKey) { offersKeyFile = false }
                    }
                    if let pending = changes.pending, !busy, !changes.busy {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("An encryption change is awaiting confirmation", systemImage: "exclamationmark.shield").font(.nativeHeading)
                            Text("Refresh to check the keys saved on Synology Chat. Another change is blocked, and the request will not be retried automatically.")
                                .font(.nativeInterface).fixedSize(horizontal: false, vertical: true)
                            // Only after a fresh read of the keys, which did not settle it.
                            if snapshot != nil { NativeClearWarningButton { try changes.acknowledge(pending); run() }.disabled(changes.recoveryError != nil) }
                        }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    if let reason = model.encryptionChangeBlockReason { Text(reason).font(.nativeInterface).foregroundColor(NativeChatColors.warning) }
                    if let snapshot {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(resetting ? "Reset encryption keys" : (snapshot.owner.isInitialized ? "Encryption is set up" : "Set up encrypted conversations")).font(.nativeHeading)
                            Text(resetting
                                 ? "Reset creates new encryption keys. Your new password will not unlock earlier encrypted messages or files. If you have the old password or a private.key file, recover access instead."
                                 : snapshot.owner.isInitialized
                                 ? "Change the password that unlocks your encrypted conversations. The same encryption keys and message history are kept."
                                 : "Create a separate password for encrypted conversations. Your NAS sign-in password does not unlock them.")
                                .font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 14) {
                            if snapshot.owner.isInitialized {
                                if resetting {
                                    Label("Earlier encrypted history is not recovered by a reset", systemImage: "exclamationmark.triangle")
                                        .font(.nativeInterface).foregroundColor(NativeChatColors.warning)
                                } else if model.encryptionUnlocked {
                                    Label("Encrypted conversations are unlocked on this Mac",systemImage:"lock.open")
                                        .font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                                    Text("Your unlocked private key can set a new encryption password, including after recovery from a private.key file. Your encryption keys and message history are kept.")
                                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
                                    if !offersKeyFile {
                                    HStack {
                                        Button("Save private key…") { saveKey() }.disabled(keyExport.busy)
                                        if keyExport.busy { ProgressView().controlSize(.small) }
                                    }
                                    Text("Keep the saved file somewhere private. Anyone with it can unlock your encrypted conversations.")
                                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                                    }
                                } else {
                                    SecureField("Current encryption password", text: $oldPassword).accessibilityLabel("Current encryption password")
                                }
                                if snapshot.connectionID?.isEmpty != false { Text("Reconnect live updates, then refresh before changing the password.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                            }
                            SecureField("New encryption password", text: $password).accessibilityLabel("New encryption password")
                            SecureField("Confirm encryption password", text: $confirmation).accessibilityLabel("Confirm encryption password")
                            Text("Use 8–64 characters. Keep this password somewhere safe.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                            if !confirmation.isEmpty, !password.utf8.elementsEqual(confirmation.utf8) { Text("The new passwords do not match.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                            Text("Encrypted conversations will lock when settings change. Finish any encrypted drafts and transfers first.")
                                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                            Button(actionTitle) {
                                if resetting { reviewReset(); return }
                                let change: ChatEncryptionChange
                                if !snapshot.owner.isInitialized { change = .setup(password:password,confirmation:confirmation) }
                                else if model.encryptionUnlocked { change = .rewrapUnlocked(password:password,confirmation:confirmation) }
                                else { change = .rewrap(oldPassword:oldPassword,password:password,confirmation:confirmation) }
                                clearPasswords(); run(change)
                            }.buttonStyle(NativeSendButtonStyle()).disabled(!valid).keyboardShortcut(.return, modifiers: .command)
                        }.textFieldStyle(.nativeDialog).disabled(busy || changes.busy || changes.pending != nil || changes.recoveryError != nil)
                        if snapshot.owner.isInitialized {
                            Button("Renew encryption keys…") { showingRenewal = true }
                                .disabled(busy || changes.busy || keyExport.busy || changes.pending != nil || changes.recoveryError != nil || model.encryptionChangeBlockReason != nil)
                            if resetting {
                                Button("Keep existing keys") { resetting = false; clearPasswords(); failure = nil }
                                    .disabled(busy || changes.busy)
                            } else {
                                if !model.encryptionUnlocked {
                                    Text("If you saved a private.key file, unlock with that file first, then return here to choose a new encryption password.")
                                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
                                }
                                Button("Reset encryption keys…") { resetting = true; clearPasswords(); failure = nil; notice = nil }
                                    .disabled(busy || changes.busy || keyExport.busy || changes.pending != nil || changes.recoveryError != nil)
                            }
                        }
                    }
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }
            if busy {
                Divider()
                Button("Stop waiting") {
                    if saving { snapshot = nil }
                    request = UUID(); task?.cancel(); busy = false; saving = false; clearPasswords()
                    failure = "Stopped waiting. Refresh encryption status before making another change."
                }.padding(20)
            }
        }.frame(width: 650, height: 650).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
            .nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(busy || changes.busy)
            .modifier(NativeUnfinishedWorkTracking(model: model, work: saving || changes.busy ? .submission
                : keyExport.busy || offersKeyFile || showingRenewal || !(oldPassword + password + confirmation).isEmpty ? .openEditor : nil))
            .onAppear { epoch = model.accountGeneration; model.conversationLibraryVisible = true; run() }
            .onDisappear { request = UUID(); task?.cancel(); exportTask?.cancel(); keyExport.cancel(); resetReview = nil; showingResetReview = false; clearPasswords(); model.conversationLibraryVisible = false }
            .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
            .onChange(of: model.connected) { if !$0 { dismiss() } }
            .sheet(isPresented: $showingRenewal, onDismiss: { run() }) { NativeEncryptionRenewalView(model: model) }
            .alert("Reset encryption keys?", isPresented: $showingResetReview, presenting: resetReview) { review in
                Button("Cancel", role: .cancel) { resetReview = nil }
                Button("Reset encryption keys", role: .destructive) {
                    guard resetting, valid else { resetReview = nil; clearPasswords(); return }
                    let change = ChatEncryptionChange.reset(password: password, confirmation: confirmation, review: review)
                    resetReview = nil; clearPasswords(); run(change)
                }
            } message: { review in
                Text("Account: \(review.accountLabel)\n\nThis replaces your encryption keys. The new password will not unlock earlier encrypted messages or files. This app cannot undo the reset. Use your old password or saved private.key file to recover access instead, if available.")
            }
    }
    private func clearPasswords() { oldPassword = ""; password = ""; confirmation = "" }
    private func reviewReset() {
        guard valid, let snapshot, snapshot.accountGeneration == model.accountGeneration else { return }
        do {
            resetReview = try ChatEncryptionResetReview(snapshot: snapshot, accountLabel: model.accountDisplay)
            showingResetReview = true
        } catch { failure = "Refresh encryption status before reviewing a reset." }
    }
    private func saveKey() {
        guard !busy, !changes.busy, !keyExport.busy else { return }
        failure = nil; notice = nil
        exportTask = Task { @MainActor in
            do {
                let saved = try await model.saveEncryptionKey()
                try Task.checkCancellation()
                if saved { offersKeyFile = false; notice = "Private key saved. Keep the file somewhere private." }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { failure = "Could not save the private key. Choose another location and try again." } }
        }
    }
    private func run(_ change: ChatEncryptionChange? = nil) {
        guard !busy, !changes.busy else { return }
        let original = snapshot
        if change == nil { resetting = false; resetReview = nil; clearPasswords(); snapshot = nil; if changes.recoveryError != nil { changes.retryRecovery() } }
        busy = true; saving = change != nil; failure = nil; notice = nil; offersKeyFile = false
        let token = UUID(); request = token
        task = Task { @MainActor in
            defer {
                if request == token {
                    busy = false; saving = false
                    // The keys on screen are from before the change, so only a new reading can settle it.
                    if change != nil, changes.pending != nil { snapshot = nil }
                }
            }
            do {
                let value: ChatEncryptionManagementSnapshot
                if let change, let original { value = try await model.changeEncryption(change, original: original) }
                else { value = try await model.loadEncryptionManagement() }
                try Task.checkCancellation(); guard request == token else { return }
                snapshot = value
                if case .reset? = change { resetting = false }
                if let change, model.openNewKeys(change, confirmed: value) {
                    offersKeyFile = true
                    if case .reset = change { notice = "Encryption reset confirmed. Encrypted conversations now use your new keys. Earlier encrypted history is not recovered by this reset." }
                    else { notice = "Encryption is set up and unlocked on this Mac." }
                } else if case .reset? = change {
                    notice = "Encryption reset confirmed. Unlock with your new password. Earlier encrypted history is not recovered by this reset."
                } else if change != nil { notice = "Encryption change confirmed. Unlock encrypted conversations with your new password." }
                else {
                    try await model.reconcileEncryptionChange(value)
                    guard request == token, startInReset, !openedReset, value.owner.isInitialized, changes.pending == nil, changes.recoveryError == nil else { return }
                    openedReset = true; resetting = true
                }
            } catch is CancellationError { }
            catch { if request == token { failure = (error as? ChatCryptoError)?.errorDescription ?? error.localizedDescription } }
        }
    }
}
