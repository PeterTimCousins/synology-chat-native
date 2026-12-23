import SwiftUI

extension NativeChatPreviewModel {
    /// Opens the keys that a confirmed setup or reset just created, so the key file can be saved at once.
    /// The change itself always ends locked. This only repeats, with the password that is still at hand,
    /// what the person would otherwise type again; the password is not kept.
    func openNewKeys(_ change: ChatEncryptionChange, confirmed: ChatEncryptionManagementSnapshot) -> Bool {
        let password: String
        switch change {
        case .setup(let value, _), .reset(let value, _, _): password = value
        case .rewrap, .rewrapUnlocked, .renew: return false
        }
        guard connected, !encryptionUnlocked, confirmed.accountGeneration == accountGeneration, confirmed.owner.userID == userID,
              encryptionChanges.pending == nil, encryptionChanges.recoveryError == nil,
              let pair = encryptionKeyPair, pair.isInitialized,
              ChatEncryptionWriteRecord.pairFingerprint(pair) == ChatEncryptionWriteRecord.pairFingerprint(confirmed.owner.pair) else { return false }
        do { try unlockEncryption(password: password) } catch { return false }
        return true
    }
}

/// Shown once, straight after new keys are made. The key exists nowhere else in a form that opens without the password.
struct NativeEncryptionKeyOffer: View {
    let busy: Bool
    let save: () -> Void
    let decline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Save your private key", systemImage: "key").font(.nativeHeading)
            Text("This file can open your encrypted conversations if you forget your encryption password. Without the password or this file, they cannot be opened again.")
                .font(.nativeInterface).fixedSize(horizontal: false, vertical: true)
            Text("Keep the saved file somewhere private. Anyone with it can unlock your encrypted conversations.")
                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Save private key…", action: save).buttonStyle(NativeSendButtonStyle()).disabled(busy)
                Button("Not now", action: decline).buttonStyle(NativeDialogButtonStyle()).disabled(busy)
                if busy { ProgressView().controlSize(.small) }
            }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
