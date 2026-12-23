import SwiftUI

/// The action under "you can now use encrypted conversations". Nothing is created until the person
/// finishes the setup window.
struct NativeEncryptionSetupNotice: View {
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        if model.hasEncryptionKeyPair {
            Label("Encryption is set up", systemImage: "checkmark.shield").font(.nativeInterface).foregroundColor(NativeChatColors.success)
        } else {
            Button("Set up encryption…") { model.requestEncryptionSetup() }.disabled(!model.canSetUpEncryptionFromNotice)
        }
    }
}

extension NativeChatPreviewModel {
    func offersEncryptionSetup(_ post: ChatPost) -> Bool {
        post.type == "system" && post.system_props?.offersEncryptionSetup == true && !serverPolicy.encryptionDisabled
    }
    var canSetUpEncryptionFromNotice: Bool { connected && !sending && !isEditingMessage && !hasEncryptionKeyPair }

    /// The main window shows the setup window. A sheet owned by the message row would close,
    /// and lose a typed password, when new messages push that row out of view.
    func requestEncryptionSetup() {
        guard canSetUpEncryptionFromNotice else { return }
        encryptionSetupRequests.send()
    }
}
