import SwiftUI

struct NativeEncryptionRenewalView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject private var changes: ChatEncryptionChangeCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var review: ChatEncryptionRenewalReview?
    @State private var busy = false
    @State private var confirmed = false
    @State private var failure: String?
    @State private var task: Task<Void, Never>?
    @State private var request = UUID()
    @State private var account = -1
    init(model: NativeChatPreviewModel, review: ChatEncryptionRenewalReview? = nil) {
        self.model = model; self.changes = model.encryptionChanges; _review = State(initialValue: review)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Renew encryption keys", systemImage: "arrow.triangle.2.circlepath").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
            if confirmed {
                Label("Key renewal confirmed", systemImage: "checkmark.shield").foregroundColor(NativeChatColors.success)
                Text("Your encryption password is unchanged. Unlock your conversations, then save a new private.key file. Your previous key file does not unlock the new key pair.")
            } else {
                Text("Create a new private key while keeping the keys that unlock your joined encrypted conversations and archived history. Your encryption password stays the same.")
                if let review {
                    Text(review.accountLabel).font(.nativeHeading)
                    Text("Encrypted conversations: \(review.channelCount)")
                    Text("Encrypted archive periods: \(review.archiveCount)")
                    if !review.omissions.isEmpty {
                        NativeRenewalOmissionsView(omissions: review.omissions, accepted: Binding(
                            get: { self.review?.acceptsOmissions == true },
                            set: { self.review = self.review?.acceptingOmissions($0) })).disabled(busy)
                    }
                    Text("These lists will be checked again before renewal. The account key and every migrated conversation and archive key must be confirmed afterward.")
                        .font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                    Text("Save your existing private key before renewal. Keep this backup until renewal is confirmed; it preserves a recovery option if the server does not finish the change.")
                        .font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                    if review.hasKeyBackup {
                        Label("Existing key backup saved", systemImage: "checkmark.shield").foregroundColor(NativeChatColors.success)
                    } else {
                        Button("Save existing private key…") { saveBackup(review) }.disabled(busy)
                    }
                } else {
                    SecureField("Current encryption password", text: $password).textFieldStyle(.nativeDialog)
                    Text("Checking does not change your keys. Anything your current key cannot open is listed for you to review before renewal.")
                        .font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                }
            }
            if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning) }
            if changes.pending != nil, !busy, !changes.busy {
                Text("An encryption change is awaiting confirmation. Return to Encryption settings and refresh. It will not be retried automatically.").foregroundColor(NativeChatColors.warning)
            }
            if busy { ProgressView() }
            HStack {
                Button(confirmed ? "Done" : "Cancel") { task?.cancel(); password = ""; dismiss() }.keyboardShortcut(.cancelAction).disabled(changes.busy)
                Spacer()
                if !confirmed {
                    Button(review == nil ? "Check encrypted history" : "Renew encryption keys") { run() }
                        .buttonStyle(NativeSendButtonStyle())
                        .disabled(busy || changes.busy || changes.pending != nil || changes.recoveryError != nil || (review == nil && password.isEmpty) || review?.isReadyToRenew == false)
                }
            }
        }.padding(20).frame(width: 580).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
            .nativeChatAppearance().tint(NativeChatColors.accent)
            .onAppear { account = model.accountGeneration }
            .interactiveDismissDisabled(changes.busy)
            // A change that is being written must finish, or its result would be unknown.
            .onDisappear { request = UUID(); if !changes.busy { task?.cancel() }; password = ""; review = nil }
            .onChange(of: model.accountGeneration) { if $0 != account { dismiss() } }
            .onChange(of: model.connected) { if !$0 { dismiss() } }
    }
    private func saveBackup(_ reviewed: ChatEncryptionRenewalReview) {
        guard !busy else { return }
        let token = UUID(); request = token; busy = true; failure = nil
        task = Task { @MainActor in
            defer { if request == token { busy = false } }
            do {
                let backedUp = try await model.saveEncryptionRenewalBackup(reviewed)
                try Task.checkCancellation(); guard request == token else { return }
                if let backedUp { review = backedUp }
            } catch is CancellationError { if request == token { review = nil } }
            catch { if request == token { failure = "Could not save the private key. Choose another location and try again." } }
        }
    }
    private func run() {
        guard !busy, !changes.busy, changes.pending == nil else { return }
        let token = UUID(); request = token; busy = true; failure = nil
        let enteredPassword = password; password = ""
        task = Task { @MainActor in
            defer { if request == token { busy = false } }
            do {
                if let review {
                    _ = try await model.changeEncryption(.renew(review: review), original: review.snapshot)
                    try Task.checkCancellation(); guard request == token else { return }
                    self.review = nil; confirmed = true
                } else {
                    let value = try await model.prepareEncryptionRenewal(password: enteredPassword)
                    try Task.checkCancellation(); guard request == token else { return }
                    review = value
                }
            } catch is CancellationError { if request == token { review = nil } }
            catch { if request == token { review = nil; failure = error.localizedDescription } }
        }
    }
}
