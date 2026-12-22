import AppKit

/// Window close and every AppKit termination route share the same local review.
/// No editor text is copied or sent by this prompt.
@MainActor enum NativeMessageEditExitPrompt {
    enum Action { case closeWindow,quit }

    static func confirmEditorExit(model:NativeChatPreviewModel,action:Action,
        present:(NSAlert)->NSApplication.ModalResponse = { $0.runModal() }) -> Bool {
        let owner = model.activeMessageEditor
        let session = owner.flatMap { model.messageEditorSession(owner:$0) }
        guard confirm(isEditing:model.isEditingMessage,isSaving:model.isSavingMessageEdit,action:action,present:present) else { return false }
        // Modal review runs a nested event loop. An old discard choice cannot
        // authorize a replacement editor or a save that started meanwhile.
        guard model.activeMessageEditor == owner,
              owner.flatMap({ model.messageEditorSession(owner:$0) }) == session,
              !model.isSavingMessageEdit else { return false }
        // Closing the window keeps uploads running in the background. Quitting stops them.
        if action == .quit,model.uploading || model.uploads.hasUnsentFiles,!model.uploadStopApproved {
            guard confirmUploadStop(isUploading:model.uploading || model.uploads.isActive,present:present) else { return false }
            model.uploadStopApproved = true
        }
        if let owner { model.endMessageEditing(owner:owner) }
        // Ending an AppKit sheet alone leaves SwiftUI's thread binding true,
        // allowing it to reattach before the deferred termination request.
        // Retire that presentation only after the user's exit decision.
        if action == .quit,model.threadRoot != nil { model.closeThread() }
        return true
    }

    static func confirmUploadStop(isUploading:Bool = true,present:(NSAlert)->NSApplication.ModalResponse = { $0.runModal() })->Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isUploading ? "Quit while a file is uploading?" : "Quit without sending these files?"
        alert.informativeText = isUploading ? "The upload will stop, and the file may not be sent." : "Some files were not sent. They will no longer be attached when you open Chat again."
        let keep = alert.addButton(withTitle:isUploading ? "Keep Uploading" : "Keep Files")
        keep.keyEquivalent = "\r"
        keep.keyEquivalentModifierMask = []
        let quit = alert.addButton(withTitle:"Quit Anyway")
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        return present(alert) == .alertSecondButtonReturn
    }

    static func confirm(isEditing:Bool,isSaving:Bool,action:Action,
                        present:(NSAlert)->NSApplication.ModalResponse = { $0.runModal() })->Bool {
        guard isEditing else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if isSaving {
            alert.messageText = "A message edit is still saving"
            alert.informativeText = "Wait for the save to finish before closing this window or quitting. If the result cannot be confirmed, check the message before trying again."
        } else {
            alert.messageText = action == .quit ? "Quit without saving your message edit?" : "Close without saving your message edit?"
            alert.informativeText = "Your unsaved message edit will be discarded. Choose Keep Editing to return to it."
        }
        let keep = alert.addButton(withTitle:"Keep Editing")
        keep.keyEquivalent = "\r"
        keep.keyEquivalentModifierMask = []
        if !isSaving {
            let discard = alert.addButton(withTitle:action == .quit ? "Quit Without Saving" : "Close Without Saving")
            discard.hasDestructiveAction = true
            discard.keyEquivalent = ""
        }
        // Closing the alert, Escape, unknown responses and a pending save all
        // retain the editor. Only the explicit destructive button permits exit.
        let response = present(alert)
        return !isSaving && response == .alertSecondButtonReturn
    }
}
