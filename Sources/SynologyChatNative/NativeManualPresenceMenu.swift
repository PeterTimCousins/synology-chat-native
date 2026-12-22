import SwiftUI

extension NativeChatPreviewModel {
    var canSwitchManualPresence: Bool { connected && !manualPresenceBusy && !manualPresenceNeedsRefresh && manualAway != nil }

    /// Switches at once, for the menu. The change is checked against the server before and after, and never repeated.
    func switchManualPresence(away: Bool) async {
        guard canSwitchManualPresence, let userID, manualAway != away else { return }
        let epoch = accountGeneration
        do { _ = try await setManualPresence(away: away, original: .init(userID: userID, away: !away, accountGeneration: epoch)) }
        catch {
            guard epoch == accountGeneration, !(error is CancellationError) else { return }
            // Another client already made this same choice.
            if !manualPresenceNeedsRefresh, manualAway == away { return }
            self.error = (error as? ChatManualPresenceFailure)?.message ?? NativeLocalizedStrings.text("Could not change your availability. Try again.")
        }
    }

    /// The account's line in the sidebar while it is connected.
    var manualPresenceStatus: LocalizedStringKey {
        manualPresenceNeedsRefresh ? "Availability not confirmed" : manualAway == true ? "Away · Connected" : "Connected"
    }
}

/// The checkmark shows the choice saved on the server, so the menu never claims a change that was not confirmed.
struct NativeManualPresenceMenuItems: View {
    @ObservedObject var model: NativeChatPreviewModel
    let openAvailability: () -> Void

    var body: some View {
        if model.manualPresenceNeedsRefresh {
            Button("Check your availability…", action: openAvailability).disabled(!model.connected)
        } else {
            Toggle("Appear away", isOn: Binding(get: { model.manualAway == true }, set: { away in Task { await model.switchManualPresence(away: away) } }))
                .disabled(!model.canSwitchManualPresence)
            Button("Availability…", action: openAvailability).disabled(!model.connected)
        }
    }
}
