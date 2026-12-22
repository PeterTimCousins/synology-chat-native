import Foundation

/// Saving and pinning from a thread's card. Each title follows the state the server last confirmed.
struct NativeThreadCardAction: Identifiable, Equatable {
    enum Change: Equatable { case saved(Bool), pinned(Bool), verifyPin }
    let title: String
    let change: Change
    let enabled: Bool
    var id: String { title }
}

extension NativeChatPreviewModel {
    func threadCardActions(_ root: ChatPost) -> [NativeThreadCardAction] {
        guard canShowMessageSummary(root) else { return [] }
        let saved = root.is_star == true
        var actions = [NativeThreadCardAction(title: saved ? "Remove from saved" : "Save message", change: .saved(!saved), enabled: canAct(on: root))]
        let readOnly = channels.first { $0.id == root.channel_id }.flatMap(readOnlyConversation) != nil
        guard !readOnly, !root.isReply, canBrowsePinsAndFiles(root.channel_id) else { return actions }
        if pinStateNeedsRefresh.contains(root.id) {
            actions.append(.init(title: "Verify pin state", change: .verifyPin, enabled: !pendingMessageActions.contains(root.id)))
        } else {
            actions.append(.init(title: root.isPinned ? "Unpin message" : "Pin message", change: .pinned(!root.isPinned), enabled: canPin(root)))
        }
        return actions
    }

    /// `false` when the server did not confirm the change. Nothing is sent again.
    func applyThreadCardChange(_ change: NativeThreadCardAction.Change, to root: ChatPost) async -> Bool {
        // The card can change between opening its menu and choosing from it.
        guard threadCardActions(root).contains(where: { $0.change == change && $0.enabled }) else { return true }
        switch change {
        case .saved(let saved): return await setBookmark(root, enabled: saved)
        case .pinned(let pinned): return await setPinned(root, enabled: pinned)
        case .verifyPin: return await refreshPinState(root)
        }
    }
}
