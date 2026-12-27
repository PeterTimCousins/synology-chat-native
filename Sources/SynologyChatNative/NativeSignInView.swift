import SwiftUI

struct NativeSignInPresentation: Identifiable {
    let id = UUID()
    /// A saved session that the server no longer accepts cannot be continued.
    var refused: ChatAccount? = nil
    #if DEBUG
    var fixtureAuthentication: ChatAuthentication? = nil
    var fixtureDefaults: UserDefaults? = nil
    #endif
}

extension View {
    func nativeSignInSheet(_ selection: Binding<NativeSignInPresentation?>, onDismiss: (() -> Void)? = nil,
                           onSignIn: @escaping (ChatAccount, String?) async -> Void) -> some View {
        sheet(item: selection, onDismiss: onDismiss) { presentation in
            NativeSignInView(presentation: presentation, isCurrent: { selection.wrappedValue?.id == presentation.id },
                             onSignIn: onSignIn)
                .id(presentation.id)
        }
    }
}

private struct NativeSignInView: View {
    let presentation: NativeSignInPresentation
    let isCurrent: () -> Bool
    let onSignIn: (ChatAccount, String?) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var otp = ""
    @State private var asGuest = false
    @State private var challenge: ChatSignInChallenge?
    @State private var codeStep: ChatSignInCodeStep?
    @State private var codeAuthentication: ChatAuthentication?
    @State private var trustDevice = false
    @FocusState private var passwordFocused: Bool
    @FocusState private var addressFocused: Bool
    /// The field that a refused sign-in is about. It gets the keyboard once the form takes text again.
    private enum Correction { case address, password, code }
    @State private var correction: Correction?
    @State private var codeRefusals = 0
    @State private var remember = true
    @State private var mutating = false
    @State private var authenticationTask: Task<Void, Never>?
    @StateObject private var savedSignIn = NativeSavedSignInRestore()
    /// Offered only when there is a session to continue.
    @State private var lastSession: ChatAccount?
    @State private var error: String?
    @State private var showPrivateSignIn = false
    private var working: Bool { authenticationTask != nil || mutating || savedSignIn.working }
    private var identity: ChatSignInIdentity { .init(address: address, username: username, asGuest: asGuest) }
    private var requiresOTP: Bool { challenge?.identity == identity }
    private var allowsSavedSignIn: Bool {
        #if DEBUG
        presentation.fixtureAuthentication == nil
        #else
        true
        #endif
    }
    private var formDefaults: UserDefaults? {
        #if DEBUG
        presentation.fixtureAuthentication == nil ? .standard : presentation.fixtureDefaults
        #else
        .standard
        #endif
    }

    init(presentation: NativeSignInPresentation, isCurrent: @escaping () -> Bool, onSignIn: @escaping (ChatAccount, String?) async -> Void) {
        self.presentation = presentation; self.isCurrent = isCurrent; self.onSignIn = onSignIn
        // Fill the form before it is first shown, so the keyboard can start in the password.
        let last = formDefaults.flatMap(NativeSignInForm.load)
        _address = State(initialValue: last?.address ?? formDefaults?.string(forKey: Defaults.chatURL) ?? "")
        _username = State(initialValue: last?.username ?? "")
        _asGuest = State(initialValue: last?.asGuest ?? false)
        _remember = State(initialValue: NativeSignInForm.keepsSignedIn(last))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Connect to your Synology").nativeDialogTitle()
                Text("Your messages stay on your server. Sign in directly to use the native client.")
                    .foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Server address").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    TextField("HTTPS address or QuickConnect ID", text: $address).textFieldStyle(.nativeDialog)
                        .accessibilityLabel("Server address").focused($addressFocused)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(asGuest ? "Guest email or username" : "Username").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    TextField(asGuest ? "Guest email or username" : "Username", text: $username).textFieldStyle(.nativeDialog)
                        .accessibilityLabel(asGuest ? "Guest email or username" : "Username")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Password").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    SecureField("Password", text: $password).textFieldStyle(.nativeDialog).accessibilityLabel("Password")
                        .focused($passwordFocused)
                }
                if requiresOTP {
                    NativeSignInCodeFields(otp: $otp, trustDevice: $trustDevice, emergencyCode: codeStep?.emergencyCode, authentication: codeAuthentication, refusals: codeRefusals)
                }
                Toggle("Sign in as a guest", isOn: $asGuest)
                if asGuest {
                    Text("Use your existing guest account from a Chat invitation. The guest_ account prefix is added automatically.")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                }
                if allowsSavedSignIn {
                    Toggle("Keep me signed in on this Mac", isOn: $remember)
                    Text(NativeChatAppConfiguration.allowsPrivateSignInFile
                         ? "You stay signed in until you sign out. Private local sign-in uses the separate file you control."
                         : "You stay signed in until you sign out. Your password and verification codes are never saved.")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                    if lastSession != nil { Button("Forget last session") {
                        guard !working else { return }
                        mutating = true
                        Task {
                            defer { mutating = false }
                            do {
                                try await ChatAccountKeychain.removeAsync(); lastSession = nil
                                self.error = NativeLocalizedStrings.text("Your last session was removed from this Mac. Sign in with your password.")
                            }
                            catch { self.error = NativeLocalizedStrings.text("Could not remove your last session from Keychain.") }
                        }
                    }.buttonStyle(NativeLinkButtonStyle()).font(.nativeDetail) }
                    Button("Stop trusting this Mac") {
                        guard !working else { return }
                        mutating = true
                        Task {
                            defer { mutating = false }
                            do {
                                try await ChatDeviceTrustKeychain().removeAll()
                                self.error = NativeLocalizedStrings.text("This Mac is no longer trusted. Accounts with two-step verification need a code at the next sign-in.")
                            } catch { self.error = NativeLocalizedStrings.text("Could not remove this Mac’s trust from Keychain.") }
                        }
                    }.buttonStyle(NativeLinkButtonStyle()).font(.nativeDetail)
                        .help("Removes the trust saved on this Mac for every account, so a verification code is needed again")
                }
            }.disabled(working)
            if let error { Text(error).foregroundColor(NativeChatColors.warning).font(.nativeInterface).fixedSize(horizontal: false, vertical: true) }
            if allowsSavedSignIn, NativeChatAppConfiguration.allowsPrivateSignInFile {
                Button("Use private local sign-in file…") { showPrivateSignIn = true }
                    .disabled(working).buttonStyle(NativeLinkButtonStyle())
            }
            HStack {
                if allowsSavedSignIn, let lastSession, presentation.refused.map({ ChatAccountKeychain.matchesSession(lastSession, $0) }) != true {
                    Button(savedSignIn.working ? NativeLocalizedStrings.text("Restoring sign-in…") : NativeLocalizedStrings.object("Continue as %@", lastSession.username)) {
                        guard !working else { return }
                        error = nil
                        savedSignIn.start(onSignIn: { account in
                            guard isCurrent() else { return }
                            await onSignIn(account, nil)
                        }, onFailure: { failure in
                            guard isCurrent() else { return }
                            error = NativeLocalizedStrings.text(failure == .missing ? "There is no session to continue. Sign in with your password." : "Could not read your last session from Keychain. Sign in with your password.")
                        })
                    }.disabled(working)
                }
                Spacer()
                Button("Cancel") { retireSignIn(); dismiss() }.keyboardShortcut(.cancelAction).disabled(mutating)
                Button(authenticationTask == nil ? "Sign in" : "Signing in…") {
                    guard !working else { return }
                    authenticationTask = Task { await signIn() }
                }
                    .keyboardShortcut(.defaultAction).buttonStyle(NativeSendButtonStyle())
                    .disabled(working || address.isEmpty || username.isEmpty || password.isEmpty || (requiresOTP && otp.isEmpty))
            }
        }.padding(28).frame(width: 440).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text).nativeChatAppearance()
            .onChange(of: identity) { _ in
                // A code belongs to one account. The typed password stays, because correcting an address or a
                // name should not mean typing it again, and it is only ever sent by pressing Sign in.
                challenge = nil; otp = ""; error = nil
            }
            .onChange(of: password) { _ in
                if requiresOTP { challenge = nil; otp = ""; error = nil }
            }
            .onChange(of: working) { working in
                guard !working, let field = correction else { return }
                correction = nil
                passwordFocused = false; addressFocused = false
                // The fields accept the keyboard only after this update.
                DispatchQueue.main.async {
                    switch field {
                    case .address: addressFocused = true
                    case .password: passwordFocused = true
                    case .code: codeRefusals += 1
                    }
                }
            }
            .onChange(of: error) { if let error = $0 { NativeAnnouncement.post(error) } }
            .onAppear { if !address.isEmpty, !username.isEmpty { passwordFocused = true } }
            .task { if allowsSavedSignIn { lastSession = try? await ChatAccountKeychain.loadAsync() } }
            .onDisappear { retireSignIn() }
            .onReceive(NotificationCenter.default.publisher(for: NativeApplicationQuit.confirmedNotification)) { _ in
                retireSignIn(); showPrivateSignIn = false; dismiss()
            }
            .sheet(isPresented: $showPrivateSignIn) {
                NativePrivateSignInView { account, warning in
                    guard isCurrent() else { return }
                    await onSignIn(account, warning)
                }
            }
    }

    private func retireSignIn() {
        authenticationTask?.cancel()
        authenticationTask = nil
        savedSignIn.cancel()
        password = ""; otp = ""; challenge = nil
    }

    @MainActor private func signIn() async {
        guard !Task.isCancelled, isCurrent() else { return }
        error = nil
        let attempt = identity
        let verificationCode = challenge?.verificationCode(otp, for: attempt) ?? ""
        #if DEBUG
        let authentication = presentation.fixtureAuthentication ?? ChatAuthentication(deviceTrust: ChatDeviceTrustKeychain())
        #else
        let authentication = ChatAuthentication(deviceTrust: ChatDeviceTrustKeychain())
        #endif
        do {
            var account = try await authentication.signIn(address: attempt.address, username: attempt.username, password: password, otp: verificationCode, asGuest: attempt.asGuest,
                                                          trustDevice: requiresOTP && trustDevice)
            try Task.checkCancellation()
            guard isCurrent() else { return }
            password = ""; otp = ""
            if let formDefaults { NativeSignInForm(address: attempt.address, username: attempt.username, asGuest: attempt.asGuest, keepsSignedIn: allowsSavedSignIn ? remember : nil).save(to: formDefaults) }
            var warning: String?
            if allowsSavedSignIn {
                mutating = true
                warning = await ChatSavedSignInPreference.apply(account: account, remember: remember)
                mutating = false
                if !remember && warning == nil { account.sessionStorage = .memory }
                try Task.checkCancellation()
                guard isCurrent() else { return }
            } else {
                account.sessionStorage = .memory
            }
            warning = warning ?? authentication.deviceTrustWarning
            // Dismissing the sheet on success must leave the account connection running.
            authenticationTask = nil
            await onSignIn(account, warning)
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            authenticationTask = nil
            guard identity == attempt else { return }
            let codeWasShown = requiresOTP
            switch error {
            case ChatSignInError.otpRequired, ChatSignInError.otpInvalid:
                // Keep the user's own choice while they retry a code.
                if !requiresOTP { trustDevice = authentication.codeStep?.wasTrusted == true }
                challenge = .init(identity: attempt)
                codeStep = authentication.codeStep; codeAuthentication = authentication
                otp = ""
            case let failure as ChatSignInError where failure.endsVerification:
                challenge = nil
                otp = ""
            // The code was not accepted for this session, and each code works only once.
            case ChatSignInError.rejected(119): otp = ""
            default: break
            }
            if error is ChatQuickConnectError { correction = .address }
            else if case ChatSignInError.invalidAddress = error { correction = .address }
            else if case ChatSignInError.serverNotFound = error { correction = .address }
            else if !requiresOTP { correction = .password }
            // The code field takes the keyboard by itself when it appears.
            else if codeWasShown { correction = .code }
            self.error = (error as? ChatSignInError)?.errorDescription ?? (error as? ChatQuickConnectError)?.errorDescription
                ?? NativeLocalizedStrings.text("Sign-in failed. Check your server address and try again.")
        }
    }
}
