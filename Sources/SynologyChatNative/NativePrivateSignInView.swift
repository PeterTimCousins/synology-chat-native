import SwiftUI

/// Only the preview exposes this user-requested development sign-in route.
struct NativePrivateSignInView: View {
    let onSignIn: (ChatAccount, String?) async -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var signIn = NativePrivateSignIn()
    @State private var otp = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Private local sign-in", systemImage: "lock.shield").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
            Text("The preview reads your local file directly. Your password is not displayed here or saved to Keychain.")
                .foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            Text("The file contains a local plaintext password protected by owner-only permissions. Remove it when you no longer need preview sign-in.")
                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            Text("The normal Synology session is reused across preview rebuilds. Synology can request a new verification code when that session expires or is revoked.")
                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            if signIn.working { ProgressView("Signing in from local file…") }
            if let failure = signIn.failure { Text(failure.message).font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
            if signIn.requiresOTP {
                TextField("Verification code", text: $otp).textFieldStyle(.nativeDialog).disabled(signIn.working)
            }
            HStack {
                Button("Cancel") { signIn.cancel(); otp = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(signIn.requiresOTP ? "Verify and sign in" : "Try local sign-in") { run() }
                    .buttonStyle(NativeSendButtonStyle()).disabled(signIn.working || (signIn.requiresOTP && otp.isEmpty))
            }
        }.padding(20).frame(width: 460).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text).nativeChatAppearance()
            .onAppear { run() }
            .onDisappear { signIn.cancel(); otp = "" }
    }
    private func run() {
        signIn.start(otp: otp) { account in await onSignIn(account, signIn.warning) }
        otp = ""
    }
}
