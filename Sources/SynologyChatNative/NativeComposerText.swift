import AppKit
import SwiftUI

/// Edits use UTF-16 ranges, matching NSTextView and Synology's string offsets.
/// Invalid/stale selections fall back to the end without splitting a surrogate.
enum ChatComposerEdit {
    struct Result: Equatable { let text: String; let selection: NSRange }
    static func validRange(_ selection: NSRange, in text: String) -> Range<String.Index>? {
        let count = text.utf16.count
        guard selection.location >= 0, selection.length >= 0, selection.location <= count,
              selection.length <= count - selection.location, let range = Range(selection, in: text),
              let start = range.lowerBound.samePosition(in: text),
              let end = range.upperBound.samePosition(in: text) else { return nil }
        return start..<end
    }
    static func insert(_ token: String, into text: String, selection: NSRange, separated: Bool = false) -> Result {
        let valid = validRange(selection, in: text)
        let range = valid ?? text.endIndex..<text.endIndex
        let prefix = text[..<range.lowerBound]; let suffix = text[range.upperBound...]
        let before = separated && prefix.last.map({ !$0.isWhitespace }) == true ? " " : ""
        // A line break ends the line being written; the insertion point stays in front of it.
        let after = separated && (suffix.first.map({ !$0.isWhitespace || $0.isNewline }) ?? true) ? " " : ""
        let value = before + token + after
        let edited = String(prefix) + value + String(suffix)
        let existingSeparator = separated && after.isEmpty && suffix.first?.isWhitespace == true ? String(suffix.first!).utf16.count : 0
        return .init(text: edited, selection: NSRange(location: prefix.utf16.count + value.utf16.count + existingSeparator, length: 0))
    }
}

/// Plain native editing with an explicit selection binding. Local undo history
/// belongs to this composer instance, never another conversation or editor.
enum NativeComposerCompletionKey { case previous, next, previousPage, nextPage, tab, backtab, left, right, accept, dismiss, caretMoved }

struct NativeComposerText: NSViewRepresentable {
    /// A SwiftUI button can receive its key equivalent before the embedded
    /// native responder. Check composition again at the actual action boundary.
    @MainActor static var allowsComposerAction: Bool {
        !NSApp.windows.contains { window in
            window.isKeyWindow && (window.firstResponder as? NSTextView)?.hasMarkedText() == true
        }
    }
    @MainActor final class EditorTarget {
        fileprivate weak var view: ComposerTextView?
        /// The height that an inline editor's field had last.
        var fieldHeight: CGFloat?

        var hasKeyboard: Bool { view.map { $0.window?.firstResponder === $0 } ?? false }

        /// AppKit can hold provisional input before the draft binding receives it.
        var markedSource: String? {
            guard let view, view.hasMarkedText() else { return nil }
            return view.emojiProjection?.source ?? view.string
        }

        func format(_ style: ChatComposerEdit.Style) {
            view?.onFormat?(style)
        }

        func revealSuggestions(_ panel: NSView) {
            guard let view, view.window?.firstResponder === view, view.isEditable, view.acceptsInput(),
                  let field = view.enclosingScrollView, let reader = panel.enclosingScrollView,
                  field.enclosingScrollView === reader, let document = reader.documentView else { return }
            let visible = reader.documentVisibleRect
            let editor = document.convert(field.bounds, from: field)
            let suggestions = document.convert(panel.bounds, from: panel)
            let area = editor.union(suggestions)
            guard visible.intersects(editor), !visible.contains(suggestions), area.height <= visible.height else { return }
            document.scrollToVisible(area)
        }

        /// Room for an inline editor and its buttons, in the timeline's own coordinates.
        func inlineMaximum(minimum: CGFloat) -> CGFloat? {
            guard let view, let window = view.window?.contentView?.bounds.height,
                  let reader = view.enclosingScrollView?.enclosingScrollView else { return nil }
            return max(minimum, min(NativeAutocompleteComposer.maximumHeight(inWindowOf: window, minimum: minimum), reader.contentView.bounds.height - 90).rounded(.down))
        }

        /// The field has the keyboard from the moment its picker opens. Another text view that has it after closing was chosen by the closing click.
        func followPicker(open: Bool, _ focused: Binding<Bool>) {
            if open { focused.wrappedValue = true } else { reclaimKeyboard(focused) }
        }

        /// Takes the keyboard back after a popover closes, unless the click that closed it gave it to another text view.
        func reclaimKeyboard(_ focused: Binding<Bool>) {
            DispatchQueue.main.async { [weak self] in
                guard let view = self?.view, let window = view.window else { return }
                if let other = window.firstResponder as? NSView, other !== view, other.window === window, other is NSText || other is NSDatePicker { return }
                focused.wrappedValue = true
            }
        }

        func revealInsertionPoint() {
            guard let view, view.window?.firstResponder === view, view.isEditable, view.acceptsInput(),
                  let layout = view.layoutManager, let container = view.textContainer,
                  let field = view.enclosingScrollView, let reader = field.enclosingScrollView, let document = reader.documentView else { return }
            let editor = document.convert(field.bounds, from: field)
            // The text system reports no screen position for a line outside the reader, so ask the layout.
            layout.ensureLayout(for: container)
            let location = NSMaxRange(view.selectedRange()), length = view.string.utf16.count
            let line: NSRect
            if length == 0 || location >= length && view.string.last?.isNewline == true { line = layout.extraLineFragmentRect }
            else { line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: min(location, length - 1)), effectiveRange: nil) }
            let origin = view.textContainerOrigin
            let caret = document.convert(line.offsetBy(dx: origin.x, dy: origin.y), from: view).insetBy(dx: 0, dy: -8)
            let visible = reader.documentVisibleRect
            // Someone who has scrolled away from the editor stays there.
            guard visible.intersects(editor), caret.height.isFinite, caret.minY < visible.minY || caret.maxY > visible.maxY else { return }
            document.scrollToVisible(NSRect(x: visible.minX, y: caret.minY, width: 1, height: caret.height))
        }

        func insert(_ kind: ChatReactionKind, into source: String) -> Bool {
            guard let view, view.window != nil, view.isEditable, view.acceptsInput(), !view.hasMarkedText(),
                  let projection = view.emojiProjection, projection.source.utf8.elementsEqual(source.utf8) else { return false }
            view.insertEmoji(kind, replacing: view.selectedRange())
            return true
        }
    }

    typealias LiteralHighlights = (String, (NSRange, String) -> Bool) -> [NSRange]
    @Binding var text: String
    @Binding var selection: NSRange
    var focused: Binding<Bool>
    let label: String
    static let attachmentHelp = "Drop files or paste an image to review attachments before sending."
    var help = Self.attachmentHelp
    var mentionNames: [Int64: String] = [:]
    var literalHighlights: LiteralHighlights?
    var resolvePastedMentions: ((String, NSRange, Int) -> ChatExactMentions.PastedMentions?)?
    var typedMentions: ((String, Int) -> [ChatExactMentions.TypedMention])?
    /// Copied people arrive as the names that were visible, never as "@u:12".
    var pastesPlainNames = false
    var acceptsInput: () -> Bool = { true }
    var editorTarget: EditorTarget?
    var onAttachmentInput:((NativeComposerAttachmentInput)->Void)? = nil
    /// Set only while Return should send or save instead of starting a new line.
    var onSubmit: (() -> Void)? = nil
    /// Dialog fields leave Tab to keyboard navigation.
    var tabMovesFocus = false
    /// The text is one line: Return never adds another, not even with Shift.
    var returnAlwaysSubmits = false
    var onCompletionKey: ((NativeComposerCompletionKey) -> Bool)? = nil
    var onClosingEmoji: ((String, NSRange) -> (NSRange, ChatReactionKind)?)? = nil
    var onHeightChanged:((CGFloat)->Void)? = nil
    @Environment(\.isEnabled) private var enabled
    @AppStorage(NativeDesktopPreferences.checksSpellingKey) private var checksSpelling = true
    @AppStorage(NativeDesktopPreferences.correctsSpellingKey) private var correctsSpelling = false
    @AppStorage(NativeDesktopPreferences.smartQuotesKey) private var smartQuotes = false
    @AppStorage(NativeDesktopPreferences.smartDashesKey) private var smartDashes = false
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        makeComposerView(coordinator:context.coordinator)
    }
    /// Shared native construction for hidden lifecycle checks.
    func makeComposerView(coordinator:Coordinator)->SizingScroll {
        let scroll = SizingScroll()
        scroll.drawsBackground = false; scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        let view = ComposerTextView(frame: .zero)
        view.isRichText = false; view.isEditable = enabled; view.allowsUndo = true; view.drawsBackground = false
        applySubstitutions(to: view); view.isContinuousSpellCheckingEnabled = checksSpelling
        view.onSubstitutionsChanged = { [weak coordinator, weak view] in
            guard let parent = coordinator?.parent, let view else { return }
            parent.correctsSpelling = view.isAutomaticSpellingCorrectionEnabled
            parent.smartQuotes = view.isAutomaticQuoteSubstitutionEnabled; parent.smartDashes = view.isAutomaticDashSubstitutionEnabled
        }
        view.onSpellCheckingChanged = { [weak coordinator] checks in coordinator?.parent.checksSpelling = checks }
        view.submitAction = { [weak coordinator] in
            guard let coordinator, coordinator.parent.enabled else { return nil }
            return coordinator.parent.onSubmit
        }
        view.tabMovesFocus = tabMovesFocus; view.returnAlwaysSubmits = returnAlwaysSubmits
        view.font = .systemFont(ofSize: 14); view.textColor = NSColor.labelColor
        view.insertionPointColor = .labelColor; view.textContainerInset = NSSize(width: 4, height: 4)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.displaysInlineEmoji = onClosingEmoji != nil || editorTarget != nil
        view.mentionNames = mentionNames; view.pastesPlainNames = pastesPlainNames
        view.literalHighlights = { [weak coordinator] source, allowsMultiword in
            coordinator?.parent.literalHighlights?(source, allowsMultiword) ?? []
        }
        view.resolvePastedMentions = { [weak coordinator] source, range, caret in
            coordinator?.parent.resolvePastedMentions?(source, range, caret)
        }
        view.typedMentions = { [weak coordinator] source, caret in
            coordinator?.parent.typedMentions?(source, caret) ?? []
        }
        editorTarget?.view = view
        view.textStorage?.setAttributedString(view.presentation(of: text))
        coordinator.shownText = text
        view.refreshLiteralHighlights(admittingMultiword: true)
        view.delegate = coordinator
        view.acceptsInput = { [weak coordinator] in coordinator?.parent.acceptsInput() == true }
        view.registerForDraggedTypes(NativeComposerAttachmentReader.types)
        view.setAccessibilityHelp(help)
        view.onAttachmentInput = onAttachmentInput
        view.followDraft = { [weak coordinator, weak view] in if let view { coordinator?.followDraft(view) } }
        view.onCompletionKey = { [weak coordinator] key in
            guard let coordinator, coordinator.parent.enabled else { return false }
            return coordinator.parent.onCompletionKey?(key) ?? false
        }
        view.onClosingEmoji = { [weak coordinator] text, selection in
            guard let coordinator, coordinator.parent.enabled else { return nil }
            return coordinator.parent.onClosingEmoji?(text, selection)
        }
        view.onFormat = { [weak coordinator, weak view] style in
            guard let coordinator, let view, view.window != nil, view.isEditable,
                  !view.hasMarkedText(), coordinator.parent.enabled, view.acceptsInput() else { return }
            let projection = view.emojiProjection
            let source = projection?.source ?? view.string
            guard source.utf8.elementsEqual(coordinator.parent.text.utf8) else { return }
            let selection = projection?.sourceRange(view.selectedRange()) ?? view.selectedRange()
            let edit = ChatComposerEdit.format(style, text: source, selection: selection, names: view.mentionNames)
            coordinator.parent.text = edit.text; coordinator.parent.selection = edit.selection
            coordinator.parent.focused.wrappedValue = true
        }
        view.onFocusChanged = { [weak coordinator] active in
            DispatchQueue.main.async { coordinator?.parent.focused.wrappedValue = active }
        }
        scroll.documentView = view
        view.setAccessibilityLabel(label)
        coordinator.configureHeightReporter(scroll:scroll,view:view)
        return scroll
    }
    private func applySubstitutions(to view: ComposerTextView) {
        if view.isAutomaticSpellingCorrectionEnabled != correctsSpelling { view.isAutomaticSpellingCorrectionEnabled = correctsSpelling }
        if view.isAutomaticQuoteSubstitutionEnabled != smartQuotes { view.isAutomaticQuoteSubstitutionEnabled = smartQuotes }
        if view.isAutomaticDashSubstitutionEnabled != smartDashes { view.isAutomaticDashSubstitutionEnabled = smartDashes }
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.detachHeightReporter()
        guard let view = scroll.documentView as? ComposerTextView else { return }
        if coordinator.parent.editorTarget?.view === view { coordinator.parent.editorTarget?.view = nil }
        view.acceptsInput = { false }
        view.submitAction = { nil }; view.followDraft = nil; view.onSpellCheckingChanged = nil; view.onSubstitutionsChanged = nil
        view.onClosingEmoji = nil; view.onCompletionKey = nil; view.delegate = nil; view.onFocusChanged = nil; view.onFormat = nil;view.onAttachmentInput = nil;view.unregisterDraggedTypes()
        view.undoManager?.removeAllActions(); view.string = ""
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? ComposerTextView else { return }
        context.coordinator.updating = true
        defer { context.coordinator.updating = false;context.coordinator.configureHeightReporter(scroll:scroll,view:view) }
        view.isEditable = enabled; view.setAccessibilityLabel(label); view.setAccessibilityHelp(help)
        view.onAttachmentInput = onAttachmentInput
        // AppKit owns provisional IME text until it commits. A surrounding
        // model/layout update can carry the last committed binding; applying
        // that value or its selection here would discard the composition.
        guard !view.hasMarkedText() else { context.coordinator.holdReturnedText(); return }
        context.coordinator.heldText = ""
        context.coordinator.shownText = text
        if view.isContinuousSpellCheckingEnabled != checksSpelling { view.isContinuousSpellCheckingEnabled = checksSpelling }
        applySubstitutions(to: view)
        let namesChanged = view.mentionNames != mentionNames
        view.mentionNames = mentionNames
        var projection = view.emojiProjection
        if !(projection?.source ?? view.string).utf8.elementsEqual(text.utf8) {
            view.breakUndoCoalescing()
            if text.isEmpty {
                view.string = text
                view.undoManager?.removeAllActions() // A sent/cleared draft must not revive through Undo.
            } else {
                view.replaceWithUndo(text)
            }
            projection = view.emojiProjection
        } else if namesChanged, view.undoManager?.canUndo != true, view.undoManager?.canRedo != true,
                  let storage = view.textStorage, let updated = view.updatedMentionLabels() {
            // Historical AppKit undo ranges refer to display offsets. A draft
            // with undo history refreshes its labels with the next undoable edit.
            storage.setAttributedString(updated)
            projection = view.emojiProjection
        }
        view.refreshLiteralHighlights()
        let desired = ChatComposerEdit.validRange(selection, in: text) == nil ? NSRange(location: text.utf16.count, length: 0) : selection
        let displaySelection = projection?.displayRange(desired) ?? desired
        let nativeSelection = view.selectedRange()
        let editingName = projection?.cutsMention(nativeSelection) == true && projection?.sourceRange(nativeSelection) == desired
        if nativeSelection != displaySelection && !editingName {
            view.setSelectedRange(displaySelection)
        }
        if focused.wrappedValue, enabled, view.window?.firstResponder !== view {
            DispatchQueue.main.async { [weak view] in
                guard let view, context.coordinator.parent.focused.wrappedValue, view.isEditable, view.acceptsInput() else { return }
                view.window?.makeFirstResponder(view)
            }
        }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeComposerText
        var updating = false
        private weak var heightScroll:SizingScroll?
        private weak var heightView:ComposerTextView?
        private var heightEpoch = UUID()
        private var heightQueued = false
        private var lastHeight:CGFloat?
        private var hasHadWindow = false
        private(set) var heightMeasurementCount = 0
        /// The draft as this view last showed or reported it.
        var shownText = ""
        /// Unsent text put back in front of the draft that this view does not show yet.
        var heldText = ""
        func holdReturnedText() {
            let draft = parent.text
            // Text that was sent or shown since is no longer held.
            guard !draft.isEmpty, !draft.utf8.elementsEqual(shownText.utf8) else { heldText = ""; return }
            guard draft.hasSuffix(shownText) else { return }
            heldText = String(draft.dropLast(shownText.count))
        }
        /// The next key can arrive before SwiftUI shows that a message left the draft or came back to it.
        func followDraft(_ view: ComposerTextView) {
            guard parent.text.isEmpty, !shownText.isEmpty, !view.hasMarkedText() else { holdReturnedText(); return }
            updating = true
            view.string = ""
            view.undoManager?.removeAllActions()
            shownText = ""; heldText = ""
            updating = false
            scheduleHeightReport()
        }
        init(_ parent: NativeComposerText) { self.parent = parent }
        func configureHeightReporter(scroll:NSScrollView,view:ComposerTextView) {
            guard parent.onHeightChanged != nil,let sizingScroll = scroll as? SizingScroll else { detachHeightReporter();return }
            if heightScroll !== sizingScroll || heightView !== view { attachHeightReporter(scroll:sizingScroll,view:view) }
            else { scheduleHeightReport() }
        }
        func attachHeightReporter(scroll:SizingScroll,view:ComposerTextView) {
            detachHeightReporter();heightScroll = scroll;heightView = view;hasHadWindow = scroll.window != nil
            scroll.onSizingLayout = { [weak self] in self?.scheduleHeightReport() }
            scroll.onSizingWindowChanged = { [weak self,weak scroll] in
                guard let self,let scroll,self.heightScroll === scroll else { return }
                self.cancelHeightReports()
                if scroll.window != nil { self.hasHadWindow = true }
                self.scheduleHeightReport()
            }
            scheduleHeightReport()
        }
        func detachHeightReporter() {
            heightScroll?.onSizingLayout = nil;heightScroll?.onSizingWindowChanged = nil
            heightScroll = nil;heightView = nil;hasHadWindow = false;cancelHeightReports()
        }
        private func cancelHeightReports() { heightEpoch = UUID();heightQueued = false;lastHeight = nil }
        func scheduleHeightReport() {
            guard parent.onHeightChanged != nil else { cancelHeightReports();return }
            guard !heightQueued,let scroll = heightScroll,let view = heightView,
                  !hasHadWindow || scroll.window != nil,scroll.documentView === view else { return }
            heightQueued = true
            let epoch = heightEpoch,window = scroll.window.map(ObjectIdentifier.init)
            DispatchQueue.main.async { [weak self,weak scroll,weak view] in
                guard let self,self.heightEpoch == epoch else { return }
                self.heightQueued = false
                guard let scroll,let view,self.heightScroll === scroll,self.heightView === view,
                      scroll.documentView === view,(view.delegate as? Coordinator) === self,
                      scroll.window.map(ObjectIdentifier.init) == window,
                      self.parent.onHeightChanged != nil else { return }
                scroll.layoutSubtreeIfNeeded();view.layoutSubtreeIfNeeded()
                guard let height = NativeComposerMeasuredHeight.height(in:view,scale:scroll.window?.backingScaleFactor ?? 1) else { return }
                guard self.heightEpoch == epoch,self.heightScroll === scroll,self.heightView === view,
                      scroll.documentView === view,(view.delegate as? Coordinator) === self,
                      scroll.window.map(ObjectIdentifier.init) == window,let callback = self.parent.onHeightChanged else { return }
                self.heightMeasurementCount += 1
                guard self.lastHeight != height else { return }
                self.lastHeight = height;callback(height)
            }
        }
        func textDidChange(_ notification: Notification) {
            guard !updating, parent.acceptsInput(), let view = notification.object as? ComposerTextView else { return }
            let projection = view.emojiProjection
            parent.selection = reportedSelection(projection?.sourceRange(view.selectedRange()) ?? view.selectedRange())
            shownText = projection?.source ?? view.string
            parent.text = heldText + shownText
            scheduleHeightReport()
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updating, parent.acceptsInput(), let view = notification.object as? ComposerTextView else { return }
            parent.selection = reportedSelection(view.emojiProjection?.sourceRange(view.selectedRange()) ?? view.selectedRange())
        }
        private func reportedSelection(_ range: NSRange) -> NSRange {
            NSRange(location: range.location + heldText.utf16.count, length: range.length)
        }
        /// People's names and emoji are not spelling mistakes.
        func textView(_ textView: NSTextView, shouldSetSpellingState value: Int, range: NSRange) -> Int {
            guard value != 0, let storage = textView.textStorage, NSMaxRange(range) <= storage.length else { return value }
            var isToken = false
            storage.enumerateAttributes(in: range) { attributes, _, stop in
                guard attributes[NativeComposerTokens.attribute] != nil || attributes[NativeComposerTokens.literalMention] != nil else { return }
                isToken = true
                stop.pointee = true
            }
            return isToken ? 0 : value
        }
        func textDidBeginEditing(_ notification: Notification) { if !updating { parent.focused.wrappedValue = true } }
        func textDidEndEditing(_ notification: Notification) { if !updating { parent.focused.wrappedValue = false } }
    }
    final class SizingScroll:NSScrollView {
        /// Inside a list, a field with nothing more to scroll must not hold the wheel.
        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY
            if abs(delta) > abs(event.scrollingDeltaX), let parent = superview?.enclosingScrollView {
                let bounds = contentView.constrainBoundsRect(contentView.bounds)
                let next = contentView.constrainBoundsRect(bounds.offsetBy(dx: 0, dy: delta > 0 ? -1 : 1))
                if abs(next.minY - bounds.minY) <= 0.5 / (window?.backingScaleFactor ?? 1) { return parent.scrollWheel(with: event) }
            }
            super.scrollWheel(with: event)
        }
        /// The page reaches under the title bar. macOS would otherwise reserve space for it here and hide the content.
        override var automaticallyAdjustsContentInsets: Bool { get { false } set { super.automaticallyAdjustsContentInsets = false } }
        var onSizingLayout:(()->Void)?
        var onSizingWindowChanged:(()->Void)?
        private var lastSizingWidth:CGFloat?
        override func layout() {
            super.layout()
            let width = contentSize.width
            if lastSizingWidth != width { lastSizingWidth = width;onSizingLayout?() }
        }
        override func setFrameSize(_ newSize:NSSize) {
            let previous = frame.size;super.setFrameSize(newSize)
            if previous.width != newSize.width { onSizingLayout?() }
            // A suggestion list can take most of a fixed field, so keep the line being typed in sight.
            if newSize.height < previous.height { DispatchQueue.main.async { [weak self] in
                guard let view = self?.documentView as? NSTextView, view.window?.firstResponder === view else { return }
                view.scrollRangeToVisible(view.selectedRange())
            } }
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow();onSizingWindowChanged?() }
    }
    final class ComposerTextView: NSTextView {
        var onCompletionKey: ((NativeComposerCompletionKey) -> Bool)?
        var onClosingEmoji: ((String, NSRange) -> (NSRange, ChatReactionKind)?)?
        /// The current send or save action while Return submits, otherwise nil.
        var submitAction: () -> (() -> Void)? = { nil }
        var tabMovesFocus = false
        var returnAlwaysSubmits = false
        var onSpellCheckingChanged: ((Bool) -> Void)?
        override func toggleContinuousSpellChecking(_ sender: Any?) {
            super.toggleContinuousSpellChecking(sender)
            onSpellCheckingChanged?(isContinuousSpellCheckingEnabled)
        }
        var onSubstitutionsChanged: (() -> Void)?
        override func toggleAutomaticSpellingCorrection(_ sender: Any?) { super.toggleAutomaticSpellingCorrection(sender); onSubstitutionsChanged?() }
        override func toggleAutomaticQuoteSubstitution(_ sender: Any?) { super.toggleAutomaticQuoteSubstitution(sender); onSubstitutionsChanged?() }
        override func toggleAutomaticDashSubstitution(_ sender: Any?) { super.toggleAutomaticDashSubstitution(sender); onSubstitutionsChanged?() }
        // A menu can change the active editor before SwiftUI updates isEditable.
        // Consult its current owner at AppKit's text mutation boundary as well.
        var acceptsInput: () -> Bool = { true }
        private var pendingEmojiContext: (source: String, suffixLength: Int)?
        private var compositionSnapshot: (text: NSAttributedString, selection: NSRange)?
        private var applyingCandidate = false
        private var hasNativeEdit = false
        var mentionNames: [Int64: String] = [:]
        var pastesPlainNames = false
        var literalHighlights: LiteralHighlights?

        /// A visual attribute keeps text editing and selection at native UTF-16
        /// offsets, even inside an encrypted username with spaces.
        fileprivate func refreshLiteralHighlights(admittingMultiword: Bool = false, acceptedRanges: Set<NSRange> = []) {
            guard !hasMarkedText(), let storage = textStorage, storage.length > 0 else { return }
            let full = NSRange(location: 0, length: storage.length)
            var previous: [NSRange: String] = [:]
            storage.enumerateAttribute(NativeComposerTokens.literalMention, in: full) { value, range, _ in
                if let label = value as? String { previous[range] = label }
            }
            guard !previous.isEmpty || storage.string.contains("@") else { return }
            let projection = NativeComposerTokens(storage)
            let source = projection.source as NSString
            let visible = storage.string as NSString
            let matches = literalHighlights?(projection.source) { range, label in
                admittingMultiword || acceptedRanges.contains(range) || previous[projection.displayRange(range)]?.utf8.elementsEqual(label.utf8) == true
            } ?? []
            var desired: [NSRange: String] = [:]
            for range in matches {
                let displayRange = projection.displayRange(range)
                let label = source.substring(with: range)
                if visible.substring(with: displayRange).utf8.elementsEqual(label.utf8) { desired[displayRange] = label }
            }
            guard previous != desired else { return }
            storage.beginEditing()
            for range in previous.keys {
                storage.removeAttribute(NativeComposerTokens.literalMention, range: range)
                storage.removeAttribute(.backgroundColor, range: range)
            }
            for (range, label) in desired {
                storage.addAttributes([NativeComposerTokens.literalMention: label, .backgroundColor: NativeComposerTokens.mentionBackground], range: range)
            }
            storage.endEditing()
        }

        var resolvePastedMentions: ((String, NSRange, Int) -> ChatExactMentions.PastedMentions?)?
        var typedMentions: ((String, Int) -> [ChatExactMentions.TypedMention])?

        override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
            guard acceptsInput(), super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else { return false }
            guard replacementString != nil, applyingCandidate || !hasMarkedText(),
                  !composerUndo.isUndoing, !composerUndo.isRedoing,
                  affectedCharRange.location != NSNotFound else { return true }
            hasNativeEdit = true
            if NSMaxRange(affectedCharRange) >= (string as NSString).length {
                pendingEmojiContext?.suffixLength = 0
            } else if let projection = emojiProjection {
                let suffixLength = projection.source.utf16.count - NSMaxRange(projection.sourceRange(affectedCharRange))
                if let previous = pendingEmojiContext {
                    // An input method may extend its replacement beyond the initial candidate.
                    pendingEmojiContext = (previous.source, min(previous.suffixLength, suffixLength))
                } else {
                    pendingEmojiContext = (projection.source, suffixLength)
                }
            }
            return true
        }

        override func didChangeText() {
            if applyingCandidate || hasMarkedText() || !reflowPendingTokens() {
                refreshLiteralHighlights(admittingMultiword: composerUndo.isUndoing || composerUndo.isRedoing)
                super.didChangeText()
            }
        }

        override func setMarkedText(_ input: Any, selectedRange: NSRange, replacementRange: NSRange) {
            if compositionSnapshot == nil, !hasMarkedText(), acceptsInput(), isEditable,
               let storage = textStorage, let projection = emojiProjection {
                let selection = self.selectedRange()
                let range = replacementRange.location == NSNotFound ? selection : replacementRange
                if !mentionNames.isEmpty || projection.source.contains("@u:") || projection.hasShortcode(after: range) {
                    breakUndoCoalescing()
                    compositionSnapshot = (NSAttributedString(attributedString: storage), selection)
                }
            }
            applyCandidate { super.setMarkedText(input, selectedRange: selectedRange, replacementRange: replacementRange) }
        }

        override func unmarkText() {
            applyCandidate { super.unmarkText() }
            refreshLiteralHighlights()
        }

        private func applyCandidate(_ change: () -> Void) {
            guard let before = compositionSnapshot, !applyingCandidate else { change(); return }
            // Candidate updates and their eventual display changes can land in different
            // AppKit event groups. Register one edit when the input method commits.
            applyingCandidate = true
            composerUndo.disableUndoRegistration()
            change()
            let finished = !hasMarkedText()
            if finished { _ = reflowPendingTokens() }
            composerUndo.enableUndoRegistration()
            applyingCandidate = false
            if finished {
                compositionSnapshot = nil
                if let storage = textStorage, !before.text.isEqual(to: storage) {
                    composerUndo.registerUndo(withTarget: self) { view in
                        view.replacePresentationWithUndo(before.text, selection: before.selection)
                    }
                }
                breakUndoCoalescing()
            }
        }

        private func reflowPendingTokens() -> Bool {
            let previous = pendingEmojiContext
            pendingEmojiContext = nil
            let recognizeNames = hasNativeEdit
            hasNativeEdit = false
            guard let textStorage, let projection = emojiProjection,
                  !composerUndo.isUndoing, !composerUndo.isRedoing else { return false }
            let emojis = previous.flatMap { projection.reflow(in: textStorage, previousSource: $0.source,
                                                              suffixLength: $0.suffixLength, attributes: plainAttributes) }
            let changedProjection = emojis.map(NativeComposerTokens.init) ?? projection
            let selection = projection.sourceRange(selectedRange())
            let mentions = changedProjection.updatingMentions(in: emojis ?? textStorage, names: mentionNames,
                                                              attributes: plainAttributes, typingAt: selection.length == 0 ? selection.location : nil)
            let presentation = mentions ?? emojis
            let updatedProjection = presentation.map(NativeComposerTokens.init) ?? projection
            let nativeSelection = presentation == nil ? selectedRange() : updatedProjection.displayRange(selection)
            let typed: NSAttributedString?
            if recognizeNames, selection.length == 0, !mentionNames.isEmpty, updatedProjection.source.contains("@"),
               let matches = typedMentions?(updatedProjection.source, selection.location), !matches.isEmpty {
                typed = updatedProjection.markingTypedMentions(matches, in: presentation ?? textStorage, names: mentionNames)
            } else {
                typed = nil
            }
            guard let updated = typed ?? presentation else { return false }
            // Adding identity to a typed alias does not move a caret inside that alias.
            replacePresentationWithUndo(updated, selection: nativeSelection)
            return true
        }
        fileprivate func updatedMentionLabels() -> NSAttributedString? {
            guard let textStorage, let projection = emojiProjection else { return nil }
            return projection.updatingMentions(in: textStorage, names: mentionNames, attributes: plainAttributes)
        }
        var displaysInlineEmoji = false
        var emojiProjection: NativeComposerTokens? {
            guard displaysInlineEmoji, let textStorage else { return nil }
            return NativeComposerTokens(textStorage)
        }
        private var plainAttributes: [NSAttributedString.Key: Any] {
            var attributes = typingAttributes
            attributes.removeValue(forKey: NativeComposerTokens.literalMention)
            attributes.removeValue(forKey: NativeComposerTokens.attribute)
            attributes.removeValue(forKey: .backgroundColor)
            return attributes
        }
        func presentation(of source: String, preserving previous: NSAttributedString? = nil) -> NSAttributedString {
            displaysInlineEmoji ? NativeComposerTokens.display(source, attributes: plainAttributes, preserving: previous, mentionNames: mentionNames)
                : NSAttributedString(string: source, attributes: plainAttributes)
        }
        func insertEmoji(_ kind: ChatReactionKind, replacing range: NSRange) {
            breakUndoCoalescing()
            let shortcode = ":" + kind.rawValue + ":"
            let insertion: NSAttributedString
            if let projection = emojiProjection, let selected = Range(projection.sourceRange(range), in: projection.source),
               !ChatMentionCompletion.allowsEmoji(after: projection.source[..<selected.lowerBound], completing: false) {
                insertion = NSAttributedString(string: shortcode, attributes: plainAttributes)
            } else {
                insertion = NativeComposerTokens.glyph(kind, shortcode: shortcode, attributes: plainAttributes)
            }
            super.insertText(insertion, replacementRange: range)
            breakUndoCoalescing()
        }
        private func insertPlainText(_ text: String, replacing range: NSRange) {
            // AppKit can apply attributed input over the old UTF-16 range when
            // the replacement is canonically equivalent but has a different length.
            typingAttributes = plainAttributes
            super.insertText(text, replacementRange: range)
        }
        override func insertText(_ input: Any, replacementRange: NSRange) {
            if compositionSnapshot != nil {
                applyCandidate { super.insertText(input, replacementRange: replacementRange) }
                return
            }
            // Dictation and the character palette insert text without a key. A given range belongs to the text shown now.
            if replacementRange.location == NSNotFound, !hasMarkedText() { followDraft?() }
            let range = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
            if isEditable, !hasMarkedText(), (input as? String) == ":", range == selectedRange(), range.length == 0,
               let projection = emojiProjection,
               let (token, emoji) = onClosingEmoji?(projection.source, projection.sourceRange(range)) {
                insertEmoji(emoji, replacing: projection.displayRange(token))
            } else {
                if displaysInlineEmoji, !hasMarkedText(), let literal = input as? String {
                    insertPlainText(literal, replacing: replacementRange)
                } else {
                    super.insertText(input, replacementRange: replacementRange)
                }
            }
        }
        /// The selected text with its exact people, when it names any.
        private var copiedDraft: NativeDraftPasteboard? {
            guard let projection = emojiProjection, !projection.cutsMention(selectedRange()) else { return nil }
            let source = (projection.source as NSString).substring(with: projection.sourceRange(selectedRange()))
            return NativeDraftPasteboard(source: source, names: mentionNames)
        }
        override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
            super.writablePasteboardTypes + (copiedDraft == nil ? [] : [NativeDraftPasteboard.type])
        }
        override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard type == NativeDraftPasteboard.type else { return super.writeSelection(to: pasteboard, type: type) }
            return copiedDraft?.write(to: pasteboard) ?? false
        }
        /// People copied from this app, if every one of them would show as a name where the text is pasted.
        private func pastedMentions(_ pasteboard: NSPasteboard) -> String? {
            guard !pastesPlainNames, !hasMarkedText(), let source = NativeDraftPasteboard.read(from: pasteboard, names: mentionNames), let projection = emojiProjection else { return nil }
            let range = projection.sourceRange(selectedRange())
            let result = NativeComposerTokens.display((projection.source as NSString).replacingCharacters(in: range, with: source), attributes: plainAttributes, mentionNames: mentionNames)
            var people = 0
            ChatMentions.forEachPerson(in: source) { _, _ in people += 1 }
            return NativeComposerTokens(result).mentionCount(in: NSRange(location: range.location, length: source.utf16.count)) == people ? source : nil
        }
        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            followDraft?()
            guard canReceiveInput else { return false }
            // NSTextView can choose this older name even when the board advertises UTF-8 plain text.
            guard type == .string || type.rawValue == "NSStringPboardType" else {
                return super.readSelection(from: pasteboard, type: type)
            }
            guard let value = pastedMentions(pasteboard) ?? pasteboard.string(forType: type) else { return false }
            guard !value.isEmpty else { return true }
            // Synology's message field normalizes clipboard text before replacing the selection.
            let pasted = value.replacingOccurrences(of: "\u{00a0}", with: " ", options: .literal)
                .replacingOccurrences(of: "\r", with: "", options: .literal)
            breakUndoCoalescing()
            if !hasMarkedText(), let storage = textStorage, let projection = emojiProjection,
               pasted.contains(":") || projection.source.contains(":") || pasted.contains("@") || projection.source.contains("@") {
                let range = projection.sourceRange(selectedRange())
                let edited = NSMutableAttributedString(attributedString: storage)
                edited.replaceCharacters(in: selectedRange(), with: NSAttributedString(string: pasted, attributes: plainAttributes))
                let next = NativeComposerTokens(edited)
                let inserted = next.sourceRange(NSRange(location: selectedRange().location, length: pasted.utf16.count))
                let caret = NSRange(location: NSMaxRange(inserted), length: 0)
                let spans = next.literalMentionRanges(in: edited)
                let context = next.pasteContext(inserted, literalMentions: spans)
                let resolved = next.source.contains("@") ? resolvePastedMentions?(next.source, context, caret.location) : nil
                // Pasting against a displayed name may turn the entire name into
                // plain text. Reuse the original edit range only if it still fits.
                let expected = (projection.source as NSString).replacingCharacters(in: range, with: pasted)
                let replaced = resolved == nil && expected.utf8.elementsEqual(next.source.utf8) ? range : nil
                let display = NativeComposerTokens.display(resolved?.text ?? next.source, attributes: plainAttributes, preserving: storage,
                                                          replacing: replaced, excludingMentionSelection: selectedRange(), mentionNames: mentionNames)
                replacePresentationWithUndo(NativeComposerTokens.usingKnownSpelling(display), selection: NativeComposerTokens(display).displayRange(resolved?.selection ?? caret))
                var accepted = resolved?.multiwordRanges ?? []
                let delta = (resolved?.text.utf16.count ?? next.source.utf16.count) - next.source.utf16.count
                for span in spans {
                    if NSMaxRange(span) <= context.location { accepted.insert(span) }
                    if span.location >= NSMaxRange(context) {
                        accepted.insert(NSRange(location: span.location + delta, length: span.length))
                    }
                }
                refreshLiteralHighlights(acceptedRanges: accepted)
            } else {
                insertPlainText(pasted, replacing: selectedRange())
            }
            breakUndoCoalescing()
            return true
        }
        var onFormat: ((ChatComposerEdit.Style) -> Void)?
        var onAttachmentInput:((NativeComposerAttachmentInput)->Void)?
        private var attachmentDrop = false { didSet { needsDisplay = true } }
        private var canReceiveInput: Bool { isEditable && acceptsInput() }
        @discardableResult func consumeAttachment(_ pasteboard:NSPasteboard, asPlainText:Bool = false) -> Bool {
            let content = NativeComposerAttachmentReader.pasteContent(pasteboard)
            guard content != .standard else { return false }
            guard canReceiveInput else { return true }
            if (asPlainText || onAttachmentInput == nil || content == .richTextWithImage), pasteboard.availableType(from: [.string]) != nil {
                if !readSelection(from: pasteboard, type: .string) { NSSound.beep() }
            } else if content == .richTextWithImage {
                return false
            } else if let onAttachmentInput {
                onAttachmentInput(NativeComposerAttachmentReader.read(pasteboard))
            } else { NSSound.beep() }
            return true
        }
        override func paste(_ sender:Any?) { followDraft?();if canReceiveInput && !consumeAttachment(.general) { super.paste(sender) } }
        override func pasteAsPlainText(_ sender:Any?) { followDraft?();if canReceiveInput && !consumeAttachment(.general,asPlainText:true) { super.pasteAsPlainText(sender) } }
        func attachmentDragOperation(_ pasteboard:NSPasteboard) -> NSDragOperation {
            canReceiveInput && onAttachmentInput != nil && NativeComposerAttachmentReader.hasAttachment(pasteboard) ? .copy : []
        }
        override func draggingEntered(_ sender:NSDraggingInfo) -> NSDragOperation {
            guard NativeComposerAttachmentReader.hasAttachment(sender.draggingPasteboard) else { return super.draggingEntered(sender) }
            let operation:NSDragOperation = sender.draggingSourceOperationMask.contains(.copy) ? attachmentDragOperation(sender.draggingPasteboard) : [];attachmentDrop = operation == .copy;return operation
        }
        override func draggingUpdated(_ sender:NSDraggingInfo) -> NSDragOperation {
            guard NativeComposerAttachmentReader.hasAttachment(sender.draggingPasteboard) else { return super.draggingUpdated(sender) }
            let operation:NSDragOperation = sender.draggingSourceOperationMask.contains(.copy) ? attachmentDragOperation(sender.draggingPasteboard) : [];attachmentDrop = operation == .copy;return operation
        }
        override func draggingExited(_ sender:NSDraggingInfo?) { attachmentDrop = false;super.draggingExited(sender) }
        override func prepareForDragOperation(_ sender:NSDraggingInfo) -> Bool {
            if NativeComposerAttachmentReader.hasAttachment(sender.draggingPasteboard) { return sender.draggingSourceOperationMask.contains(.copy) && attachmentDragOperation(sender.draggingPasteboard) == .copy }
            return super.prepareForDragOperation(sender)
        }
        override func performDragOperation(_ sender:NSDraggingInfo) -> Bool {
            attachmentDrop = false;followDraft?()
            if NativeComposerAttachmentReader.hasAttachment(sender.draggingPasteboard) {
                // Editing state and source operations can change after hover or
                // prepare. Accept only the copy we can still stage at release.
                guard sender.draggingSourceOperationMask.contains(.copy),
                      attachmentDragOperation(sender.draggingPasteboard) == .copy else { return false }
                onAttachmentInput?(NativePromisedFiles(sender.draggingPasteboard).map(NativeComposerAttachmentInput.promised)
                    ?? NativeComposerAttachmentReader.read(sender.draggingPasteboard))
                return true
            }
            return super.performDragOperation(sender)
        }
        override func draw(_ dirtyRect:NSRect) {
            super.draw(dirtyRect)
            if attachmentDrop {
                NSColor(calibratedRed:113.0/255,green:210.0/255,blue:183.0/255,alpha:0.9).setStroke()
                let border = NSBezierPath(roundedRect:bounds.insetBy(dx:2,dy:2),xRadius:6,yRadius:6);border.lineWidth = 2;border.stroke()
            }
        }
        private func formattingStyle(_ event: NSEvent) -> ChatComposerEdit.Style? {
            let modifiers = event.modifierFlags.intersection([.command,.shift,.option,.control])
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "b" { return .bold }
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "i" { return .italic }
            if modifiers == [.command,.shift], event.charactersIgnoringModifiers?.lowercased() == "c" { return .codeBlock }
            return nil
        }
        private func protectsMarkedText(_ event: NSEvent) -> Bool {
            guard window?.isKeyWindow == true, window?.firstResponder === self,
                  isEditable, hasMarkedText() else { return false }
            let modifiers = event.modifierFlags.intersection([.command,.shift,.option,.control])
            // Consume app-level actions while the input method owns provisional
            // text. Returning false would route Command-Return to Save/Send.
            return formattingStyle(event) != nil || (modifiers == .command && [36,76].contains(event.keyCode))
        }
        private func editingShortcut(_ event: NSEvent) -> Bool {
            guard window?.isKeyWindow == true, window?.firstResponder === self,
                  isEditable else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "y" {
                redo(nil)
                return true
            }
            guard !hasMarkedText(), let style = formattingStyle(event), let onFormat else { return false }
            onFormat(style); return true
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self { followDraft?() }
            return protectsMarkedText(event) || editingShortcut(event) || super.performKeyEquivalent(with:event)
        }
        func completionShortcut(_ event: NSEvent) -> Bool {
            guard isEditable, !hasMarkedText() else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 48, modifiers == .shift { return onCompletionKey?(.backtab) ?? false }
            guard modifiers.isEmpty else { return false }
            let key: NativeComposerCompletionKey
            switch event.keyCode {
            case 125: key = .next
            case 126: key = .previous
            case 116: key = .previousPage
            case 121: key = .nextPage
            case 123: key = .left
            case 124: key = .right
            case 48: key = .tab
            case 36, 76: key = .accept
            case 53: key = .dismiss
            default: return false
            }
            return onCompletionKey?(key) ?? false
        }
        private func returnShortcut(_ event: NSEvent) -> Bool {
            guard [36, 76].contains(event.keyCode), isEditable, !hasMarkedText(), acceptsInput(),
                  let submit = submitAction() else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers == .shift, !returnAlwaysSubmits { insertNewline(nil); return true }
            guard modifiers.isEmpty || modifiers == .shift else { return false }
            // Holding the key down must not submit text typed after the first press.
            if !event.isARepeat { submit() }
            return true
        }
        private func tabShortcut(_ event: NSEvent) -> Bool {
            guard tabMovesFocus, event.keyCode == 48, !hasMarkedText() else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard modifiers.isEmpty || modifiers == .shift else { return false }
            if modifiers == .shift { window?.selectPreviousKeyView(nil) } else { window?.selectNextKeyView(nil) }
            return true
        }
        /// Call before any input reads or changes the text. The draft may have been sent or
        /// returned since this view last showed it. Changes made by the view itself must not call it.
        var followDraft: (() -> Void)?
        override func cut(_ sender: Any?) { followDraft?(); super.cut(sender) }
        override func delete(_ sender: Any?) { followDraft?(); super.delete(sender) }
        override func keyDown(with event: NSEvent) {
            followDraft?()
            if protectsMarkedText(event) { return }
            if completionShortcut(event) { return }
            if editingShortcut(event) { return }
            if returnShortcut(event) || tabShortcut(event) { return }
            let movesCaret = isEditable && !hasMarkedText() && [123, 124].contains(event.keyCode)
                && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            super.keyDown(with: event)
            // AppKit has now published the selection at the destination token.
            if movesCaret, !hasMarkedText() { _ = onCompletionKey?(.caretMoved) }
        }
        var onFocusChanged: ((Bool) -> Void)?
        override func becomeFirstResponder() -> Bool {
            let result = super.becomeFirstResponder(); if result { onFocusChanged?(true) }; return result
        }
        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder(); if result { onFocusChanged?(false) }; return result
        }
        private let composerUndo = UndoManager()
        override var undoManager: UndoManager? { composerUndo }
        func replaceWithUndo(_ value: String, selection: NSRange? = nil) {
            replacePresentationWithUndo(presentation(of: value, preserving: textStorage), selection: selection)
            refreshLiteralHighlights(admittingMultiword: true)
        }
        private func replacePresentationWithUndo(_ value: NSAttributedString, selection: NSRange?) {
            guard let textStorage else { return }
            let previous = NSAttributedString(attributedString: textStorage)
            let previousSelection = selectedRange()
            composerUndo.registerUndo(withTarget: self) { target in
                target.replacePresentationWithUndo(previous, selection: previousSelection)
            }
            textStorage.setAttributedString(value)
            setSelectedRange(selection ?? NSRange(location: value.length, length: 0))
            didChangeText()
        }
        private var canChangeHistory: Bool { isEditable && !hasMarkedText() && acceptsInput() }
        @objc func undo(_ sender: Any?) { followDraft?(); if canChangeHistory, composerUndo.canUndo { composerUndo.undo() } }
        @objc func redo(_ sender: Any?) { followDraft?(); if canChangeHistory, composerUndo.canRedo { composerUndo.redo() } }
        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == Selector(("undo:")) { return canChangeHistory && composerUndo.canUndo }
            if item.action == Selector(("redo:")) { return canChangeHistory && composerUndo.canRedo }
            if item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:)) {
                guard canReceiveInput else { return false }
                if NativeComposerAttachmentReader.pasteContent(.general) == .attachment {
                    return onAttachmentInput != nil || NSPasteboard.general.availableType(from: [.string]) != nil
                }
            }
            return super.validateUserInterfaceItem(item)
        }
    }
}
