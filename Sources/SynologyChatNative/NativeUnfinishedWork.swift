import AppKit
import SwiftUI

/// Work that opening another conversation would discard. New polls, snippets and
/// scheduled messages keep their own drafts, so they count only while being sent.
enum NativeUnfinishedWork: Equatable {
    case messageEdit, files, pastedSnippet, snippetEdit, scheduledMessage, poll, form, submission
    /// Nothing was written that quitting would lose, but a waiting notification must not close it unasked.
    case openEditor

    var waitingNotice: String {
        switch self {
        case .messageEdit: return NativeLocalizedStrings.text("A notification is waiting. Finish editing your message to open it.")
        case .files: return NativeLocalizedStrings.text("A notification is waiting. Send or close these files to open it.")
        case .pastedSnippet: return NativeLocalizedStrings.text("A notification is waiting. Send or close this snippet to open it.")
        case .snippetEdit: return NativeLocalizedStrings.text("A notification is waiting. Save or close this snippet to open it.")
        case .scheduledMessage: return NativeLocalizedStrings.text("A notification is waiting. Save or close this scheduled message to open it.")
        case .poll: return NativeLocalizedStrings.text("A notification is waiting. Save or close this poll to open it.")
        case .form: return NativeLocalizedStrings.text("A notification is waiting. Finish or close this to open it.")
        case .submission: return NativeLocalizedStrings.text("A notification is waiting. It opens when this is finished.")
        case .openEditor: return NativeLocalizedStrings.text("A notification is waiting. Close this to open it.")
        }
    }
}

extension NativeChatPreviewModel {
    var unfinishedWork: NativeUnfinishedWork? {
        if isEditingMessage { return .messageEdit }
        if let editor = unfinishedEditors.values.first(where: { $0 != .openEditor }) ?? unfinishedEditors.values.first { return editor }
        if attachmentBatch != nil { return .files }
        return pastedSnippet == nil ? nil : .pastedSnippet
    }

    private var notificationIsWaiting: Bool {
        guard connected, let scope = notificationRouting.activeScope else { return false }
        return notificationRouting.pending?.accountScope == scope
    }
    /// Shown inside the open sheet, which covers messages in the main window.
    var waitingNotificationNotice: String? { notificationIsWaiting ? unfinishedWork?.waitingNotice : nil }

    /// The click is remembered, but only a live connection can open its message.
    var notificationAwaitsConnection: Bool { notificationIsWaiting && unfinishedWork == nil && ![.live, .connecting].contains(liveStatus) }
    var notificationAwaitsReader: Bool { notificationIsWaiting && unfinishedWork == nil && liveStatus == .live && notificationHeldForTyping }

    func setUnfinishedWork(_ work: NativeUnfinishedWork?, owner: UUID) {
        // Undoing the last change must not close the editor under the person's hands.
        let current = work ?? (notificationIsWaiting && unfinishedEditors[owner] != nil ? .openEditor : nil)
        if unfinishedEditors[owner] != current { unfinishedEditors[owner] = current }
    }
    func endUnfinishedWork(owner: UUID) {
        guard unfinishedEditors.removeValue(forKey: owner) != nil else { return }
        resumeWaitingNotification()
    }
    /// Lets a sheet open another conversation itself. That choice also replaces the waiting notification.
    func leaveUnfinishedWork(owner: UUID, by navigate: () -> Bool) -> Bool {
        let work = unfinishedEditors.removeValue(forKey: owner)
        if navigate() { return true }
        unfinishedEditors[owner] = work
        return false
    }
    /// Waits for the closing sheet's own updates, as finishing a message edit does.
    func resumeWaitingNotification() {
        guard notificationIsWaiting else { return }
        Task { @MainActor [weak self] in _ = self?.openPendingNotification() }
    }
}

struct NativeUnfinishedWorkTracking: ViewModifier {
    let model: NativeChatPreviewModel
    let work: NativeUnfinishedWork?
    @State private var owner: UUID

    init(model: NativeChatPreviewModel, work: NativeUnfinishedWork?, owner: UUID = UUID()) {
        self.model = model; self.work = work; _owner = State(initialValue: owner)
    }

    func body(content: Content) -> some View {
        content
            .onAppear { model.setUnfinishedWork(work, owner: owner) }
            .onChange(of: work) { model.setUnfinishedWork($0, owner: owner) }
            .onDisappear { model.endUnfinishedWork(owner: owner) }
    }
}

struct NativeWaitingNotificationNotice: View {
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        if let notice = model.waitingNotificationNotice {
            Label { Text(verbatim: notice) } icon: { Image(systemName: "bell.badge").accessibilityHidden(true) }
                .font(.nativeInterface).foregroundColor(NativeChatColors.warning)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.vertical, 12)
                .onAppear { announce(notice) }
        }
    }

    /// The person may be typing in the sheet when the notice appears.
    private func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
