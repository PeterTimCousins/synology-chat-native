import AppKit
import SwiftUI

struct NativeCodeEditor:NSViewRepresentable {
    @Binding var text:String
    let filename:String
    var editable = true
    var wrap = false
    var findRequest = 0
    let label:String
    let forwardsVerticalScrollAtEdges: Bool
    /// Takes one file dropped on the text. Without it, files are refused rather than inserted as a path.
    var dropFile: ((URL) -> Void)?
    var searching: Binding<Bool>?
    // Binding equality can hide a canonically equivalent Unicode replacement
    // from SwiftUI. Keep a byte revision so the existing NSTextView is updated.
    private let contentRevision:Data
    init(text:Binding<String>,filename:String,editable:Bool = true,wrap:Bool = false,findRequest:Int = 0,label:String,forwardsVerticalScrollAtEdges:Bool = false,dropFile:((URL)->Void)? = nil,searching:Binding<Bool>? = nil) {
        _text = text;self.filename = filename;self.editable = editable;self.wrap = wrap;self.findRequest = findRequest;self.label = label
        self.forwardsVerticalScrollAtEdges = forwardsVerticalScrollAtEdges;self.dropFile = dropFile;self.searching = searching
        contentRevision = ChatSnippetRevision.digest(text.wrappedValue)
    }
    @Environment(\.isEnabled) private var enabled
    func makeCoordinator()->Coordinator { Coordinator(self) }
    func makeNSView(context:Context)->NSScrollView {
        let scroll = CodeScrollView();scroll.drawsBackground = false;scroll.hasVerticalScroller = true;scroll.autohidesScrollers = true
        scroll.forwardsVerticalScrollAtEdges = forwardsVerticalScrollAtEdges;scroll.searching = searching
        let storage = NSTextStorage(),layout = NSLayoutManager(),container = NSTextContainer(size:.zero)
        layout.addTextContainer(container);storage.addLayoutManager(layout)
        let view = CodeTextView(frame:.zero,textContainer:container)
        view.isRichText = false;view.allowsUndo = true;view.drawsBackground = false;view.isSelectable = true
        view.isAutomaticQuoteSubstitutionEnabled = false;view.isAutomaticDashSubstitutionEnabled = false;view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false;view.isContinuousSpellCheckingEnabled = false;view.smartInsertDeleteEnabled = false
        view.font = .monospacedSystemFont(ofSize:13,weight:.regular);view.textColor = NSColor.labelColor;view.insertionPointColor = .labelColor
        view.textContainerInset = .init(width:16,height:14);view.isVerticallyResizable = true;view.usesFindBar = true
        view.maxSize = .init(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        view.delegate = context.coordinator;view.string = text;view.setSelectedRange(.init(location:0,length:0));view.setAccessibilityLabel(label)
        scroll.documentView = view
        let ruler = CodeLineRuler(scroll:scroll,textView:view);scroll.verticalRulerView = ruler;scroll.hasVerticalRuler = true;scroll.rulersVisible = true
        context.coordinator.view = view;context.coordinator.ruler = ruler;context.coordinator.style()
        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observer = NotificationCenter.default.addObserver(forName:NSView.boundsDidChangeNotification,object:scroll.contentView,queue:.main) { [weak ruler] _ in Task { @MainActor in ruler?.needsDisplay = true } }
        return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        let oldFilename = context.coordinator.parent.filename;context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = editable && enabled
        (view as? CodeTextView)?.dropFile = dropFile
        context.coordinator.updateSource(text, filenameChanged: oldFilename != filename)
        if view.textContainer?.widthTracksTextView != wrap { (scroll as? CodeScrollView)?.resetResizePosition() }
        let position = NativeTextReadingPosition(in: view, changingWrapTo: wrap)
        scroll.hasHorizontalScroller = !wrap
        view.isHorizontallyResizable = !wrap;view.autoresizingMask = wrap ? [.width] : []
        view.textContainer?.widthTracksTextView = wrap
        view.textContainer?.containerSize = .init(width:wrap ? scroll.contentSize.width : CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        Self.sizeDocument(scroll)
        if let position {
            position.restore(in: view, scroll: scroll, settleDocument: true)
            context.coordinator.initiallyPositioned = true
        }
        if context.coordinator.findRequest != findRequest {
            context.coordinator.findRequest = findRequest
            let action = NSMenuItem();action.tag = NSTextFinder.Action.showFindInterface.rawValue;view.performTextFinderAction(action)
        }
    }
    static func sizeDocument(_ scroll:NSScrollView) {
        guard let view = scroll.documentView as? NSTextView,let layout = view.layoutManager,let container = view.textContainer else { return }
        let origin = scroll.contentView.bounds.origin
        layout.ensureLayout(for:container)
        let used = layout.usedRect(for:container),inset = view.textContainerInset
        let viewport = scroll.contentView.bounds.size
        let width = container.widthTracksTextView ? viewport.width : max(viewport.width,used.maxX+inset.width*2)
        let height = max(viewport.height,used.maxY+inset.height*2)
        view.frame = NSRect(x: 0, y: 0, width: max(0,width), height: max(0,height))
        scroll.contentView.scroll(to:origin);scroll.reflectScrolledClipView(scroll.contentView)
    }
    static func dismantleNSView(_ scroll:NSScrollView,coordinator:Coordinator) {
        coordinator.task?.cancel();coordinator.task = nil
        if let observer = coordinator.observer { NotificationCenter.default.removeObserver(observer) };coordinator.observer = nil
        if let view = scroll.documentView as? NSTextView { view.delegate = nil;view.string = "";view.undoManager?.removeAllActions() }
    }
    @MainActor final class Coordinator:NSObject,NSTextViewDelegate {
        var parent:NativeCodeEditor
        weak var view:NSTextView?
        weak var ruler:CodeLineRuler?
        var observer:NSObjectProtocol?
        var task:Task<Void,Never>?
        var findRequest = 0
        var initiallyPositioned = false
        private var committedText: String
        private var replacingSource = false
        init(_ parent:NativeCodeEditor) { self.parent = parent; committedText = parent.text }
        func updateSource(_ source: String, filenameChanged: Bool) {
            guard let view else { return }
            // While composing, AppKit displays a provisional replacement for part of the bound source.
            let current = view.hasMarkedText() ? committedText : view.string
            if source.utf8.elementsEqual(current.utf8) {
                if filenameChanged { style() }
                return
            }
            replacingSource = true
            defer { replacingSource = false }
            if view.hasMarkedText() {
                view.inputContext?.discardMarkedText()
                view.unmarkText()
            }
            (view.enclosingScrollView as? CodeScrollView)?.resetResizePosition()
            view.string = source
            committedText = source
            view.setSelectedRange(.init(location: 0, length: 0))
            view.undoManager?.removeAllActions()
            style()
        }
        func textDidChange(_ notification:Notification) {
            guard let view, !replacingSource, !view.hasMarkedText() else { return }
            committedText = view.string
            parent.text = committedText
            style()
        }
        func style() {
            task?.cancel();guard let view, !view.hasMarkedText() else { return }
            let text = view.string,language = NativeSnippetLanguage.forFilename(parent.filename).id
            ruler?.setText(text)
            task = Task { [weak self] in
                do {
                    let work = Task.detached(priority:.userInitiated) { try NativeSnippetSyntax.tokens(text,language:language) }
                    let tokens = try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
                    guard !Task.isCancelled,let self,let view = self.view,!view.hasMarkedText(),view.string.utf8.elementsEqual(text.utf8),let storage = view.textStorage else { return }
                    let selected = view.selectedRanges,undo = view.undoManager,register = view.undoManager?.isUndoRegistrationEnabled == true
                    if register { undo?.disableUndoRegistration() };defer { if register { undo?.enableUndoRegistration() } }
                    let position = view.isEditable ? nil : NativeTextReadingPosition(in: view)
                    storage.beginEditing();storage.setAttributes([.font:NSFont.monospacedSystemFont(ofSize:13,weight:.regular),.foregroundColor:NSColor.labelColor],range:.init(location:0,length:storage.length))
                    for token in tokens {
                        let color:NSColor
                        switch token.kind {
                        case .keyword:color = NativeCodeColors.keyword
                        case .string:color = NativeCodeColors.string
                        case .number:color = NativeCodeColors.number
                        case .comment:color = .secondaryLabelColor
                        }
                        storage.addAttribute(.foregroundColor,value:color,range:token.range)
                    }
                    storage.endEditing();view.selectedRanges = selected;self.ruler?.needsDisplay = true
                    if let scroll = view.enclosingScrollView {
                        NativeCodeEditor.sizeDocument(scroll)
                        if let position {
                            position.restore(in: view, scroll: scroll, settleDocument: true)
                            self.initiallyPositioned = true
                        }
                    }
                    if !self.initiallyPositioned,let scroll = view.enclosingScrollView,scroll.contentSize.width > 0 {
                        if scroll.window?.firstResponder !== view, view.selectedRange() == NSRange(location: 0, length: 0) {
                            scroll.contentView.scroll(to:.zero);scroll.reflectScrolledClipView(scroll.contentView)
                        }
                        self.initiallyPositioned = true
                    }
                } catch { }
            }
        }
    }
    final class CodeScrollView:NativeTextReaderScrollView {
        var forwardsVerticalScrollAtEdges = false
        private var positioned = false
        private var tiling = false
        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY
            if forwardsVerticalScrollAtEdges, !event.modifierFlags.contains(.shift), abs(delta) > abs(event.scrollingDeltaX),
               documentView != nil, let parent = superview?.enclosingScrollView {
                let direction: CGFloat = delta > 0 ? -1 : 1
                // Respect AppKit's ruler-adjusted limits, including when the
                // current clip origin is outside them during layout or bounce.
                let bounds = contentView.constrainBoundsRect(contentView.bounds)
                let next = contentView.constrainBoundsRect(bounds.offsetBy(dx:0,dy:direction))
                if (next.minY - bounds.minY) * direction <= 0.5 / (window?.backingScaleFactor ?? 1) {
                    parent.scrollWheel(with:event)
                    return
                }
            }
            super.scrollWheel(with:event)
        }
        override func tile() {
            guard !tiling else { return };tiling = true;defer { tiling = false }
            let origin = positioned ? contentView.bounds.origin : .zero
            super.tile()
            // Legacy scrollers can tile the clip view beneath its ruler. Keep
            // that owned gutter outside the source viewport in every style.
            if rulersVisible,let ruler = verticalRulerView {
                var frame = contentView.frame
                if frame.minX < ruler.frame.maxX {
                    let edge = ruler.frame.maxX;frame.size.width = max(0,frame.maxX-edge);frame.origin.x = edge
                    contentView.frame = frame
                }
            }
            // During sheet layout AppKit can shift a short document above the clip.
            // Keep the source origin fixed while preserving the user's scroll position.
            if let document = documentView {
                let size = contentView.bounds.size
                let frame = NSRect(x: 0, y: 0, width: max(document.frame.width, size.width),
                                   height: max(document.frame.height, size.height))
                if document.frame != frame { document.frame = frame }
            }
            positioned = true;contentView.scroll(to:origin);reflectScrolledClipView(contentView)
            // Find can move the text viewport without changing the ruler frame
            // or clip bounds. Repaint labels against the settled text geometry.
            verticalRulerView?.needsDisplay = true
        }
    }
    final class CodeTextView:NSTextView {
        private let localUndo = UndoManager()
        override var undoManager:UndoManager? { localUndo }

        /// macOS can turn two spaces into a full stop and a space. NSTextView has no switch for it,
        /// and in code the spaces are meant. It arrives as a replacement of the first space.
        override func insertText(_ string: Any, replacementRange: NSRange) {
            let typed = (string as? NSAttributedString)?.string ?? string as? String
            if typed == ". ", replacementRange.length == 1, NSMaxRange(replacementRange) <= (self.string as NSString).length,
               (self.string as NSString).substring(with: replacementRange) == " " {
                super.insertText("  ", replacementRange: replacementRange)
            } else { super.insertText(string, replacementRange: replacementRange) }
        }

        override func cancelOperation(_ sender: Any?) {
            if (enclosingScrollView as? NativeTextReaderScrollView)?.closeFindBar() != true { super.cancelOperation(sender) }
        }

        var dropFile: ((URL) -> Void)?
        /// Nil for a drag without files, which the text view handles itself.
        private func fileOperation(_ sender: NSDraggingInfo) -> NSDragOperation? {
            guard sender.draggingPasteboard.types?.contains(.fileURL) == true else { return nil }
            return isEditable && dropFile != nil && sender.draggingPasteboard.pasteboardItems?.count == 1
                && sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
        }
        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { fileOperation(sender) ?? super.draggingEntered(sender) }
        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { fileOperation(sender) ?? super.draggingUpdated(sender) }
        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
            fileOperation(sender).map { $0 == .copy } ?? super.prepareForDragOperation(sender)
        }
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let operation = fileOperation(sender) else { return super.performDragOperation(sender) }
            guard operation == .copy, let data = sender.draggingPasteboard.pasteboardItems?.first?.data(forType: .fileURL),
                  let file = try? ChatAttachmentSelection.localReference(data) else { return false }
            dropFile?(file)
            return true
        }
        override func concludeDragOperation(_ sender: NSDraggingInfo?) {
            if sender.flatMap(fileOperation) == nil { super.concludeDragOperation(sender) }
        }

        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard type == .string || type.rawValue == "NSStringPboardType",
                  let text = NativePlainText.decodeMarkedUTF8(pasteboard.data(forType: .string)) else {
                return super.readSelection(from: pasteboard, type: type)
            }
            guard isEditable else { return false }
            breakUndoCoalescing()
            insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            breakUndoCoalescing()
            return true
        }
    }
}

final class CodeLineRuler:NSRulerView {
    private weak var textView:NSTextView?
    private var starts = [0]
    override var isFlipped:Bool { true }
    init(scroll:NSScrollView,textView:NSTextView) {
        self.textView = textView;super.init(scrollView:scroll,orientation:.verticalRuler)
        clipsToBounds = true
        clientView = textView;ruleThickness = 46
    }
    required init(coder:NSCoder) { super.init(coder:coder) }
    func setText(_ text: String) {
        starts = [0]
        var previous: UInt16 = 0
        for (offset, unit) in text.utf16.enumerated() {
            switch unit {
            case 10 where previous == 13:
                starts[starts.count - 1] = offset + 1
            case 10...13, 0x85, 0x2028, 0x2029:
                // Match Character.isNewline in the snippet line count, using TextKit's UTF-16 offsets.
                starts.append(offset + 1)
            default: break
            }
            previous = unit
        }
        needsDisplay = true
    }
    func line(at offset:Int)->Int {
        var low = 0,high = starts.count
        while low < high { let mid = (low+high)/2;if starts[mid] <= offset { low = mid+1 } else { high = mid } }
        return max(1,low)
    }
    override func drawHashMarksAndLabels(in rect:NSRect) {
        NSColor(NativeChatColors.canvas).setFill();bounds.fill()
        guard let view = textView,let layout = view.layoutManager,let container = view.textContainer else { return }
        // Glyph ranges use text-container coordinates. Include the inset when
        // deciding which partially clipped source lines still need numbers.
        // Lines hidden by an outer page count too, because scrolling that page does not redraw this ruler.
        let visible = (view.enclosingScrollView?.documentVisibleRect ?? view.visibleRect).offsetBy(dx:-view.textContainerOrigin.x,dy:-view.textContainerOrigin.y)
        let range = layout.glyphRange(forBoundingRect:visible,in:container)
        let attributes:[NSAttributedString.Key:Any] = [.font:NSFont.monospacedSystemFont(ofSize:11,weight:.regular),.foregroundColor:NSColor.secondaryLabelColor]
        func draw(_ value:Int,_ lineY:CGFloat) {
            let label = String(value) as NSString
            // The Find bar can offset the text inside its clip view. visibleRect
            // describes clipping, not the text view's position in this ruler.
            let y = convert(NSPoint(x:0,y:lineY+view.textContainerOrigin.y+2),from:view).y
            label.draw(at:NSPoint(x:ruleThickness-label.size(withAttributes:attributes).width-9,y:y),withAttributes:attributes)
        }
        var last = 0
        layout.enumerateLineFragments(forGlyphRange:range) { box,_,_,glyphs,_ in
            let number = self.line(at:layout.characterIndexForGlyph(at:glyphs.location))
            if number != last { draw(number,box.minY);last = number }
        }
        if starts.last == view.textStorage?.length, layout.extraLineFragmentTextContainer === container {
            let box = layout.extraLineFragmentRect;draw(starts.count,box.minY)
        }
    }
}

private enum NativeCodeColors {
    private static func adaptive(_ dark: (Double, Double, Double), _ light: (Double, Double, Double)) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        }
    }
    static let keyword = adaptive((0.8, 0.55, 0.85), (0.46, 0.20, 0.65))
    static let string = adaptive((0.44, 0.82, 0.72), (0.08, 0.39, 0.25))
    static let number = adaptive((0.91, 0.69, 0.45), (0.58, 0.26, 0.02))
}
