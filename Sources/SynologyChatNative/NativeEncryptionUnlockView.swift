import SwiftUI
import UniformTypeIdentifiers

struct NativeEncryptionUnlockView: View {
    @ObservedObject var model: NativeChatPreviewModel
    /// Opens the reset steps after this window closes. An archive has no such route: a reset cannot open it.
    var forgotPassword: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var error: String?
    @State private var choosingKey = false
    @State private var importingKey = false
    @State private var keyScope:ChatEncryptionUnlockScope?
    @State private var request = UUID()
    @State private var task:Task<Void,Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Unlock encrypted conversations", systemImage: "lock.open").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
            NativeWaitingNotificationNotice(model: model).padding(.horizontal, -20)
            Text("Enter the encryption password you set in Synology Chat. Unlocking happens on this Mac; the password and unlocked keys are kept only for this app session.")
                .foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            SecureField("Encryption password", text: $password).textFieldStyle(.nativeDialog)
                .accessibilityLabel("Encryption password").disabled(importingKey)
            HStack {
                Button("Use private key file…") {
                    do { keyScope = try model.encryptionUnlockScope();choosingKey = true;error = nil }
                    catch { self.error = "Could not unlock these conversations." }
                }.disabled(importingKey)
                if importingKey { ProgressView().controlSize(.small);Text("Reading private key…").font(.nativeDetail) }
            }
            Text("You can also use a private.key file previously saved from Synology Chat. The file stays on this Mac and is not uploaded.")
                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
            if let forgotPassword {
                Button("Forgot password?") { cancelImport();password = "";dismiss();forgotPassword() }
                    .buttonStyle(NativeLinkButtonStyle()).disabled(importingKey)
            }
            if let error { Text(error).foregroundColor(NativeChatColors.warning).font(.nativeInterface).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Cancel") { cancelImport();password = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Unlock") {
                    defer { password = "" }
                    do { try model.unlockEncryption(password: password); dismiss() }
                    catch { self.error = (error as? ChatCryptoError)?.errorDescription ?? NativeLocalizedStrings.text("Could not unlock these conversations.") }
                }.keyboardShortcut(.defaultAction).buttonStyle(NativeSendButtonStyle()).disabled(password.isEmpty || importingKey)
            }
        }.padding(20).frame(width: 460).background(NativeChatColors.canvas)
            .foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .fileImporter(isPresented:$choosingKey,allowedContentTypes:[.data,.plainText],allowsMultipleSelection:false) { result in
                switch result {
                case .success(let files):
                    guard let file = files.first,let scope = keyScope else { return }
                    let ticket = UUID();request = ticket;importingKey = true;password = "";error = nil
                    task = Task { @MainActor in
                        defer { if request == ticket { importingKey = false;task = nil } }
                        do {
                            try await model.unlockEncryption(keyFile:file,scope:scope)
                            guard request == ticket,!Task.isCancelled else { return }
                            dismiss()
                        } catch is CancellationError { }
                        catch { if request == ticket,!Task.isCancelled { self.error = "This private key file could not unlock your account. Choose the file saved for this Synology Chat account." } }
                    }
                case .failure(let failure):
                    if (failure as NSError).code != NSUserCancelledError { error = "The private key file could not be opened." }
                }
            }
            .onChange(of:model.accountGeneration) { _ in cancelImport();dismiss() }
            .onChange(of:model.connected) { if !$0 { cancelImport();dismiss() } }
            .onDisappear { cancelImport();password = "" }
            .modifier(NativeUnfinishedWorkTracking(model: model, work: importingKey ? .submission : password.isEmpty ? nil : .openEditor))
    }
    private func cancelImport() { request = UUID();task?.cancel();task = nil;importingKey = false;keyScope = nil }
}
