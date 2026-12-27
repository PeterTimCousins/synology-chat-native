import Foundation

/// The words around text whose message, thread or conversation is no longer here.
extension NativeChatPreviewModel.RecoveredThreadEdit {
    var isEdit: Bool { if case .edit = id { return true }; return false }
    var explanation: String {
        if let lostConversation {
            switch id {
            case .edit: return NativeLocalizedStrings.object("You can no longer open “%@”. Your unsaved edit is available to copy.", lostConversation)
            case .message: return NativeLocalizedStrings.object("You can no longer open “%@”. Your unsent message is available to copy.", lostConversation)
            case .reply: return NativeLocalizedStrings.object("You can no longer open “%@”. Your unsent reply is available to copy.", lostConversation)
            }
        }
        guard isEdit else { return NativeLocalizedStrings.text("The first message of this thread is gone. Your unsent reply is available to copy.") }
        return NativeLocalizedStrings.text(threadClosed ? "The thread closed. Your unsaved edit is available to copy." : "The message is no longer shown here. Your unsaved edit is available to copy.")
    }
}

extension NativeChatPreviewModel {
    /// The unsent message and thread replies of one conversation, for a window that is about to end it.
    func unsentDrafts(in channelID: Int64) -> [String] {
        let replies = threadDrafts.filter { threadDraftChannelIDs[$0.key] == channelID }.sorted { $0.key < $1.key }.map(\.value)
        return ([drafts[channelID] ?? ""] + replies).filter { $0.contains { !$0.isWhitespace } }
    }
    func hasUnsentThreadReply(in channelID: Int64) -> Bool {
        threadDrafts.contains { threadDraftChannelIDs[$0.key] == channelID && $0.value.contains { !$0.isWhitespace } }
    }
    /// What Command-Return sends: a reply, the message, or nothing when neither box has the keyboard.
    /// After the app itself ended the thread or left the conversation, the main box has to be chosen first.
    static func boxToSend(threadIsOpen: Bool, replyFocused: Bool, composerFocused: Bool, otherFieldFocused: Bool,
                          keyboardWithheld: Bool = false) -> (inThread: Bool, sends: Bool) {
        if threadIsOpen, replyFocused { return (true, true) }
        return (false, composerFocused || !threadIsOpen && !otherFieldFocused && !keyboardWithheld)
    }
}
