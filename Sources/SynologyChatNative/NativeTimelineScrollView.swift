import AppKit

@MainActor protocol NativeTimelinePageReader: AnyObject {
    func pageFromComposer(forward: Bool) -> Bool
}

/// Each draft targets the reader displayed beside it, including in a thread sheet.
@MainActor final class NativeTimelinePaging {
    weak var reader: (any NativeTimelinePageReader)?
    let date = NativeScrollingDate()

    static func page(_ scroll: NSScrollView, forward: Bool) -> Bool {
        guard scroll.window != nil, let document = scroll.documentView else { return false }
        let visible = scroll.documentVisibleRect
        guard visible.height > 0 else { return false }
        let bounds = document.bounds
        let distance = forward == document.isFlipped ? visible.height : -visible.height
        let last = max(bounds.minY, bounds.maxY - visible.height)
        let y = min(last, max(bounds.minY, visible.minY + distance))
        // Move the clip directly. During a window key event, asking the document
        // to scroll can leave the visible clip at its previous position.
        let target = NSRect(x: visible.minX, y: y, width: visible.width, height: visible.height)
        let clip = scroll.contentView
        clip.scroll(to: clip.convert(target, from: document).origin)
        scroll.reflectScrolledClipView(clip)
        return true
    }
}

/// AppKit resolves Edit > Paste through the focused reader's responder chain.
@MainActor final class NativeTimelineAttachmentPaste: NSResponder, NSMenuItemValidation {
    private weak var scroll: NSScrollView?
    private var destination: (() -> (NativeChatPreviewModel, Bool)?)?

    func configure(model: NativeChatPreviewModel?, inThread: Bool, enabled: Bool) {
        guard let model, enabled else { destination = nil; return }
        let account = model.accountGeneration
        let channel = model.selection
        let root = inThread ? model.threadRoot?.id : nil
        let token = inThread ? model.nativeThreadViewportToken : model.historyViewportToken
        destination = { [weak model] in
            guard let model, model.accountGeneration == account, model.selection == channel,
                  !inThread || model.threadRoot?.id == root,
                  (inThread ? model.nativeThreadViewportToken : model.historyViewportToken) == token,
                  model.canReceiveConversationFileDrop(inThread: inThread) else { return nil }
            return (model, inThread)
        }
    }

    func attach(to newScroll: NSScrollView?) {
        if scroll === newScroll, newScroll?.nextResponder === self { return }
        if let scroll, scroll.nextResponder === self { scroll.nextResponder = nextResponder }
        if let previous = newScroll?.nextResponder as? NativeTimelineAttachmentPaste {
            previous.attach(to: nil)
        }
        scroll = newScroll
        nextResponder = newScroll?.nextResponder
        newScroll?.nextResponder = self
    }

    private func target() -> (NativeChatPreviewModel, Bool)? {
        guard let scroll, let window = scroll.window, window.attachedSheet == nil,
              let focus = window.firstResponder, focus === scroll || focus === scroll.documentView else { return nil }
        return destination?()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(paste(_:)), let (model, inThread) = target(), model.pastedSnippet == nil else { return false }
        let board = NSPasteboard.general
        return NativeComposerAttachmentReader.pasteContent(board) == .attachment ||
            (model.canPasteSnippet(inThread: inThread) && board.availableType(from: [.string]) != nil)
    }

    @objc func paste(_ sender: Any?) {
        pasteAttachments(from: .general)
    }

    func pasteAttachments(from board: NSPasteboard) {
        guard let (model, inThread) = target(), model.pastedSnippet == nil else { return }
        if NativeComposerAttachmentReader.pasteContent(board) == .attachment {
            model.receiveComposerAttachment(NativeComposerAttachmentReader.read(board), inThread: inThread)
        } else if model.canPasteSnippet(inThread: inThread),
                  let text = NativePlainText.decodeMarkedUTF8(board.data(forType: .string)) ?? board.string(forType: .string) {
            model.reviewPastedText(text, inThread: inThread)
        }
    }
}

final class NativeTimelineScrollView:NSScrollView, NativeTimelinePageReader {
    /// The page reaches under the title bar. macOS would otherwise reserve space for it here and hide the content.
    override var automaticallyAdjustsContentInsets: Bool { get { false } set { super.automaticallyAdjustsContentInsets = false } }
    func pageFromComposer(forward: Bool) -> Bool {
        input?()
        return NativeTimelinePaging.page(self, forward: forward)
    }

    let attachmentPaste = NativeTimelineAttachmentPaste()
    var input:(()->Void)?
    var chooseMessage: (() -> Bool)?
    /// Optional ownership around size mutation. The main-only table leaves
    /// this nil; virtual readers use it to distinguish native clamping from input.
    var viewportResize:((Bool)->Void)?
    private var viewportResizeDepth = 0
    private func beginViewportResize(_ changes:Bool) {
        guard changes else { return }
        if viewportResizeDepth == 0 { viewportResize?(true) }
        viewportResizeDepth += 1
    }
    private func endViewportResize(_ changes:Bool) {
        guard changes else { return }
        viewportResizeDepth -= 1
        if viewportResizeDepth == 0 { viewportResize?(false) }
    }
    override var frame:NSRect {
        get { super.frame }
        set {
            let changes = super.frame.size != newValue.size
            beginViewportResize(changes);super.frame = newValue;endViewportResize(changes)
        }
    }
    override func setFrameSize(_ newSize:NSSize) {
        let changes = frame.size != newSize
        beginViewportResize(changes);super.setFrameSize(newSize);endViewportResize(changes)
    }
    override var acceptsFirstResponder:Bool { true }
    override func scrollWheel(with event:NSEvent) { input?();super.scrollWheel(with:event) }
    override func keyDown(with event:NSEvent) {
        if handleNavigation(event) { return }
        super.keyDown(with:event)
    }
    /// The table has no selected rows. Its default selection-based key
    /// handling cannot page this reader, so own vertical reading commands.
    /// Editing and modified shortcuts continue through their responder.
    @discardableResult func handleNavigation(_ event:NSEvent)->Bool {
        guard event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty,
              let document = documentView else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {
            guard let responder = window?.firstResponder, responder === self || responder === document else { return false }
            return chooseMessage?() ?? false
        }
        let visible = documentVisibleRect,content = document.bounds
        let line = max(1,verticalLineScroll),page = max(line,visible.height-verticalPageScroll)
        let minimum = content.minY,maximum = max(minimum,content.maxY-visible.height)
        let target:CGFloat
        switch event.keyCode {
        case 115:target = minimum
        case 119:target = maximum
        case 116:target = visible.minY-page
        case 121:target = visible.minY+page
        case 126:target = visible.minY-line
        case 125:target = visible.minY+line
        default:return false
        }
        input?()
        contentView.scroll(to:NSPoint(x:visible.minX,y:min(maximum,max(minimum,target))))
        reflectScrolledClipView(contentView)
        return true
    }
}
