import AppKit

/// Window close and every AppKit termination route share the same local review.
/// No editor text is copied or sent by this prompt.
@MainActor enum NativeMessageEditExitPrompt {
    enum Action { case closeWindow,quit }

    static func confirmEditorExit(model:NativeChatPreviewModel,action:Action,
        present:(NSAlert)->NSApplication.ModalResponse = { $0.runModal() }) -> Bool {
        // The answers belong to this quit. One that is called off grants nothing to a later one.
        var accepted = false
        defer { if action == .quit,!accepted { model.uploadStopApproved = false;model.textLossApproved = [];model.downloadStopApproved = [] } }
        let owner = model.activeMessageEditor
        let session = owner.flatMap { model.messageEditorSession(owner:$0) }
        guard confirm(isEditing:model.isEditingMessage,isSaving:model.isSavingMessageEdit,action:action,present:present) else { return false }
        // Modal review runs a nested event loop. An old discard choice cannot
        // authorize a replacement editor or a save that started meanwhile.
        guard model.activeMessageEditor == owner,
              owner.flatMap({ model.messageEditorSession(owner:$0) }) == session,
              !model.isSavingMessageEdit else { return false }
        // Drafts that are saved come back, so only other text needs a question.
        if action == .quit { model.flushRecoverableDrafts() }
        let lost = action == .quit ? model.textLostOnQuit : (texts:[],conversations:[])
        let losesText = !lost.texts.isSubset(of:model.textLossApproved)
        // Closing the window keeps uploads running in the background. Quitting stops them.
        if action == .quit,model.uploading || model.hasUnsentFiles,!model.uploadStopApproved {
            guard confirmUploadStop(isUploading:model.uploading || model.uploads.isActive,losingTextIn:losesText ? lost.conversations : nil,present:present) else { return false }
            model.uploadStopApproved = true
        } else if losesText {
            guard confirmTextLoss(in:lost.conversations,present:present) else { return false }
        }
        // The answer covers the text that was there when it was asked for.
        if losesText { model.textLossApproved = lost.texts }
        let downloads = Set(model.downloadHistory.filter { [.transferring,.verifying].contains($0.state) }.map(\.id))
        if action == .quit,!downloads.isSubset(of:model.downloadStopApproved) {
            guard confirmDownloadStop(present:present) else { return false }
            model.downloadStopApproved = downloads
        }
        // Only now is anything let go. Text that arrived while a question was open was not part of its answer.
        let answered = action == .quit && model.textLostOnQuit.texts.isSubset(of:model.textLossApproved)
        if let owner { model.endMessageEditing(owner:owner) }
        if action == .quit { model.dismissAttachmentBatch() }
        // Ending an AppKit sheet alone leaves SwiftUI's thread binding true,
        // allowing it to reattach before the deferred termination request.
        // Retire that presentation only after the user's exit decision.
        if action == .quit,model.threadRoot != nil { model.closeThread() }
        // The captions of a closed review are in their message boxes now. AppKit reviews the same quit
        // again, and must not ask about the same words in their new place.
        if answered { model.flushRecoverableDrafts();model.textLossApproved.formUnion(model.textLostOnQuit.texts) }
        accepted = true
        return true
    }

    private static func textLossExplanation(_ conversations:[String])->String {
        let explanation = NativeLocalizedStrings.text("Some text you have written is not sent and is not saved on this Mac. Quitting removes it.")
        guard !conversations.isEmpty else { return explanation }
        return explanation + "\n" + NativeLocalizedStrings.object("Conversations: %@",ListFormatter.localizedString(byJoining:Array(conversations.prefix(5))) + (conversations.count > 5 ? "…" : ""))
    }

    static func confirmTextLoss(in conversations:[String],present:(NSAlert)->NSApplication.ModalResponse = { $0.runModal() })->Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NativeLocalizedStrings.text("Quit and remove your unsent text?")
        alert.informativeText = textLossExplanation(conversations)
        let keep = alert.addButton(withTitle:NativeLocalizedStrings.text("Cancel"))
        keep.keyEquivalent = "\r"
        keep.keyEquivalentModifierMask = []
        let quit = alert.addButton(withTitle:NativeLocalizedStrings.text("Quit Anyway"))
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        return present(alert) == .alertSecondButtonReturn
    }

    static func confirmUploadStop(isUploading:Bool = true,losingTextIn conversations:[String]? = nil,present:(NSAlert)->NSApplication.ModalResponse = { $0.runModal() })->Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isUploading ? "Quit while a file is uploading?" : "Quit without sending these files?"
        alert.informativeText = isUploading ? "The upload will stop, and the file may not be sent." : "Some files were not sent. They will no longer be attached when you open Chat again."
        if let conversations { alert.informativeText += "\n\n" + textLossExplanation(conversations) }
        let keep = alert.addButton(withTitle:isUploading ? "Keep Uploading" : "Keep Files")
        keep.keyEquivalent = "\r"
        keep.keyEquivalentModifierMask = []
        let quit = alert.addButton(withTitle:"Quit Anyway")
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        return present(alert) == .alertSecondButtonReturn
    }

    static func confirmDownloadStop(present:(NSAlert)->NSApplication.ModalResponse = { $0.runModal() })->Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NativeLocalizedStrings.text("Quit while a file is downloading?")
        alert.informativeText = NativeLocalizedStrings.text("The download will stop, and the file will not be saved.")
        let keep = alert.addButton(withTitle:NativeLocalizedStrings.text("Keep Downloading"))
        keep.keyEquivalent = "\r"
        keep.keyEquivalentModifierMask = []
        let quit = alert.addButton(withTitle:NativeLocalizedStrings.text("Quit Anyway"))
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
