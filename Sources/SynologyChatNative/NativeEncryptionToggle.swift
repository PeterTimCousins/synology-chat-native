import SwiftUI

/// What has to happen before a new channel or conversation can be encrypted.
enum NativeEncryptionReadiness: Equatable {
    case ready, unlock, setup
    /// An earlier encrypted channel has no confirmed result yet.
    case pending
    case unavailable

    /// The step to open when the person turns encryption on.
    var step: NativeEncryptionStep? {
        switch self {
        case .unlock: return .unlock
        case .setup: return .setup
        case .ready, .pending, .unavailable: return nil
        }
    }
}
enum NativeEncryptionStep: String, Identifiable {
    case unlock, setup, reset
    var id: String { rawValue }
}

@MainActor extension NativeChatPreviewModel {
    func encryptionReadiness(creatingChannel: Bool) -> NativeEncryptionReadiness {
        if serverPolicy.encryptionDisabled { return .unavailable }
        if creatingChannel, !pendingEncryptedCreations.isEmpty || encryptedCreationRecoveryError != nil { return .pending }
        guard hasEncryptionKeyPair else { return offersEncryptionSetup ? .setup : .unavailable }
        return encryptionUnlocked ? .ready : .unlock
    }
}

/// Turning encryption on opens the unlock or setup window over the form when that is needed first.
/// The switch only turns on once encryption is ready, so cancelling leaves the form as it was.
struct NativeEncryptionToggle: View {
    @ObservedObject var model: NativeChatPreviewModel
    let title: LocalizedStringKey
    let creatingChannel: Bool
    @Binding var isOn: Bool
    var available = true
    @State private var step: NativeEncryptionStep?
    @State private var shown: NativeEncryptionStep?
    @State private var forgotPassword = false
    @State private var account = -1
    @State private var coveredConversation = false
    @State private var form = Form()
    /// Outlives the last view update, so late clean-up can tell whether the form is still open.
    private final class Form { var isOpen = false }

    private var readiness: NativeEncryptionReadiness { model.encryptionReadiness(creatingChannel: creatingChannel) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(title, isOn: Binding(get: { isOn }, set: { $0 ? turnOn() : (isOn = false) }))
                .disabled(!isOn && (!available || readiness == .pending || readiness == .unavailable))
            if let explanation {
                Text(explanation).font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { form.isOpen = true }
        .onDisappear { form.isOpen = false }
        .sheet(item: $step, onDismiss: finishStep) { step in
            Group {
                switch step {
                case .unlock: NativeEncryptionUnlockView(model: model) { forgotPassword = true }
                case .setup, .reset: NativeEncryptionManagementView(model: model, startInReset: step == .reset)
                }
            }
            .onDisappear(perform: coverConversationAgain)
        }
    }

    private var explanation: LocalizedStringKey? {
        switch readiness {
        case .ready: return nil
        case .unlock: return "You will be asked for your encryption password first."
        case .setup: return "You will be asked to set up encryption first."
        case .pending: return "Review the earlier encrypted channel in Pending actions before creating another one."
        case .unavailable: return "Encryption is turned off for your account."
        }
    }

    private func turnOn() {
        guard readiness != .ready else { isOn = true; return }
        guard let next = readiness.step else { return }
        account = model.accountGeneration
        // Read once: a later step would see the value that the settings window set for itself.
        coveredConversation = model.conversationLibraryVisible
        open(next)
    }
    private func open(_ next: NativeEncryptionStep) {
        shown = next; step = next
    }
    /// The settings window says that the conversation is uncovered when it closes, but the form still covers it.
    private func coverConversationAgain() {
        guard coveredConversation else { return }
        Task { @MainActor [form, model] in if form.isOpen { model.conversationLibraryVisible = true } }
    }
    private func finishStep() {
        let finished = shown
        shown = nil
        let resets = forgotPassword
        forgotPassword = false
        guard model.connected, account == model.accountGeneration else { return }
        if resets { open(.reset); return }
        switch readiness {
        case .ready: isOn = true
        // The new keys normally stay open after setup. Ask once if they could not be opened.
        case .unlock where finished == .setup: open(.unlock)
        default: break
        }
    }
}
