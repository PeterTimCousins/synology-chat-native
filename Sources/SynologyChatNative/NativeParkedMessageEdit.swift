import SwiftUI

/// An unsaved inline edit whose row has scrolled out of the timeline. SwiftUI unloads such rows, and their text with them.
struct NativeParkedMessageEdit: Equatable {
    let owner: UUID
    let postID: Int64
    let inThread: Bool
    let text: String
    let original: String
    let selection: NSRange
    var editorHeight: CGFloat? = nil
}

/// An open inline edit whose row the virtual list keeps, but which the reader has scrolled away from.
struct NativeHiddenMessageEditor: Equatable {
    let owner: UUID
    let inThread: Bool
}

extension NativeChatPreviewModel {
    func editorIsOutOfView(inThread: Bool) -> Bool {
        hiddenMessageEditor.map { $0.owner == activeMessageEditor && $0.inThread == inThread } == true
    }

    func parkedEditScroll(inThread: Bool) -> UUID? { parkedMessageEdit?.inThread == inThread ? parkedEditScrollRequest : nil }

    /// The text for the row that loads the message again.
    func parkedMessageEdit(postID: Int64, inThread: Bool) -> NativeParkedMessageEdit? {
        guard let parked = parkedMessageEdit, parked.postID == postID, parked.inThread == inThread,
              activeMessageEditor == parked.owner else { return nil }
        return parked
    }

    /// The editor can be seen again, and its row holds the text.
    func takeParkedMessageEdit(owner: UUID) -> Bool {
        guard parkedMessageEdit?.owner == owner, activeMessageEditor == owner else { return false }
        parkedMessageEdit = nil
        return true
    }

    /// The message can leave the loaded page while its editor is out of view. Its text can then still be copied.
    func reviewParkedMessageEdit() {
        guard let parked = parkedMessageEdit, activeMessageEditor == parked.owner, !isSavingMessageEdit,
              !showsMessage(parked.postID, inThread: parked.inThread) else { return }
        // Ending the edit clears its error, but the person still needs to know that a save failed.
        let failure = error
        recoverMessageEdit(owner: parked.owner, text: parked.text)
        endMessageEditing(owner: parked.owner)
        if error == nil { error = failure }
    }

    func showsMessage(_ postID: Int64, inThread: Bool) -> Bool {
        (inThread && threadRoot?.id == postID) || timelinePosts(inThread: inThread).contains { $0.id == postID }
    }
}

/// Reports when a loaded editor comes into the visible part of its timeline.
struct NativeParkedEditVisibility: NSViewRepresentable {
    let shown: () -> Void

    func makeNSView(context: Context) -> Marker { let view = Marker(); view.shown = shown; return view }
    func updateNSView(_ view: Marker, context: Context) { view.shown = shown }

    final class Marker: NSView {
        var shown: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(check), name: NSView.boundsDidChangeNotification, object: clip)
            check()
        }
        override func layout() { super.layout(); check() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        @objc private func check() {
            // Wait for the layout that follows, because a new row can still move.
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, !bounds.isEmpty, let clip = enclosingScrollView?.contentView,
                      clip.bounds.intersection(convert(bounds, to: clip)).height >= min(40, bounds.height) else { return }
                shown?()
            }
        }
    }
}

/// Lies over the timeline. A change of the timeline's height could scroll it back to the latest message.
struct NativeParkedMessageEditNotice: View {
    @ObservedObject var model: NativeChatPreviewModel
    let inThread: Bool

    var body: some View {
        if model.parkedMessageEdit?.inThread == inThread || model.editorIsOutOfView(inThread: inThread) {
            HStack(spacing: 12) {
                Label("You have an unsaved edit in a message that is out of view.", systemImage: "pencil").font(.nativeInterface)
                Button("Return to edit") { model.parkedEditScrollRequest = UUID() }
            }.padding(.horizontal, 14).padding(.vertical, 8)
                .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(NativeChatColors.separator))
                .padding(10)
        }
    }
}
