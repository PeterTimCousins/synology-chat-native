import AppKit

/// Signing out removes local drafts and normally needs the server. Both are the person's choice.
@MainActor enum NativeSignOutPrompt {
    static func signOut(model: NativeChatPreviewModel,
                        removeSavedAccount: (ChatAccount) async throws -> Void = ChatAccountKeychain.removeAsync(ifMatching:),
                        present: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }) async {
        let session = model.accountGeneration
        if model.uploads.hasUnsentFiles {
            guard confirm("Sign out before your files are sent?",
                          "Uploads will stop, and files that were not sent will no longer be attached. Unsent drafts and unsaved edits will be removed from this Mac.",
                          action: "Sign out", present: present) else { return }
            guard model.accountGeneration == session else { return }
        } else if model.hasUnsentDrafts {
            guard confirm("Sign out and remove your unsent drafts?",
                          "Unsent drafts and unsaved edits will be removed from this Mac.",
                          action: "Sign out", present: present) else { return }
            // The alert runs its own event loop. Its answer covers only this sign-in.
            guard model.accountGeneration == session else { return }
        }
        guard model.canRevokeSession else {
            if model.connected, !model.sending, !model.connecting { model.signOutLocally() }
            return
        }
        guard await model.signOutNativeSession(removeSavedAccount: removeSavedAccount) == .unconfirmed,
              model.accountGeneration == session else { return }
        guard confirm("The server did not confirm your sign-out",
                      "You can sign out on this Mac only. This removes your saved sign-in and unsent drafts from this Mac. Your session on the server stays valid until it expires.",
                      action: "Sign out on this Mac", present: present),
              model.accountGeneration == session else { return }
        await model.signOutOnThisMac(removeSavedAccount: removeSavedAccount)
    }

    /// Only a click on the second button signs out. AppKit gives Cancel the Escape key, and Return does nothing.
    private static func confirm(_ title: String, _ message: String, action: String,
                                present: (NSAlert) -> NSApplication.ModalResponse) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NativeLocalizedStrings.text(title)
        alert.informativeText = NativeLocalizedStrings.text(message)
        alert.addButton(withTitle: NativeLocalizedStrings.text("Cancel"))
        let proceed = alert.addButton(withTitle: NativeLocalizedStrings.text(action))
        proceed.hasDestructiveAction = true
        proceed.keyEquivalent = ""
        return present(alert) == .alertSecondButtonReturn
    }
}
