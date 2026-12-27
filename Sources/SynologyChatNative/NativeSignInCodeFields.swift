import SwiftUI

/// The verification step of the sign-in form. It leaves the form with its
/// challenge, so an emergency code never carries over to another account.
struct NativeSignInCodeFields: View {
    @Binding var otp: String
    @Binding var trustDevice: Bool
    let emergencyCode: ChatEmergencyCodeRoute?
    let authentication: ChatAuthentication?
    /// Counts the refused codes, so that the next one can be typed at once.
    var refusals = 0
    @FocusState private var codeFocused: Bool
    @State private var confirming = false
    @State private var sendTask: Task<Void, Never>?
    @State private var sentOnce = false
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Verification code").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            TextField("Verification code", text: $otp).textFieldStyle(.nativeDialog).accessibilityLabel("Verification code")
                .focused($codeFocused)
            Toggle("Trust this Mac", isOn: $trustDevice).padding(.top, 4)
                .accessibilityHint("Skips the verification code the next time you sign in to this account.")
            Text("Skips the verification code the next time you sign in to this account.")
                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            if let emergencyCode, let authentication {
                Button(sendTask != nil ? "Sending emergency code…" : sentOnce ? "Email another emergency code…" : "Email an emergency code…") { confirming = true }
                    .buttonStyle(NativeLinkButtonStyle()).font(.nativeDetail).disabled(sendTask != nil).padding(.top, 2)
                    .help("Use this if you do not have your authenticator")
                    // Each email needs its own answer, so a double click cannot send two.
                    .confirmationDialog("Email an emergency code?", isPresented: $confirming, titleVisibility: .visible) {
                        Button("Send code") { send(emergencyCode, using: authentication) }
                        Button("Cancel", role: .cancel) { }
                    } message: { Text("Your NAS sends a code to the email address of this account.") }
                if let notice {
                    Text(notice).font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { codeFocused = true }
        .onChange(of: refusals) { _ in codeFocused = false; DispatchQueue.main.async { codeFocused = true } }
        .onDisappear { sendTask?.cancel() }
    }

    private func send(_ route: ChatEmergencyCodeRoute, using authentication: ChatAuthentication) {
        guard sendTask == nil else { return }
        notice = nil
        sendTask = Task { @MainActor in
            let result: String
            do {
                try await authentication.sendEmergencyCode(route)
                sentOnce = true
                result = NativeLocalizedStrings.text("Emergency code sent. Check your email and enter it above.")
            } catch is CancellationError { return }
            catch {
                if case ChatEmergencyCodeError.unconfirmed = error { sentOnce = true }
                result = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            sendTask = nil
            notice = result
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: result, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }
}
