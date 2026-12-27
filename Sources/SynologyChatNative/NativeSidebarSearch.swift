import AppKit
import SwiftUI

/// The keyboard in the search field above the conversations: Return opens the highlighted result,
/// the arrows choose another one, and Escape clears the text.
enum NativeSidebarSearch {
    /// The first result, until the arrows choose another one that is still listed.
    static func highlighted(_ choice: Int64?, in results: [Int64]) -> Int64? {
        choice.flatMap { results.contains($0) ? $0 : nil } ?? results.first
    }
    static func moved(_ choice: Int64?, by step: Int, in results: [Int64]) -> Int64? {
        guard let current = highlighted(choice, in: results).flatMap(results.firstIndex) else { return nil }
        return results[min(max(current + step, 0), results.count - 1)]
    }
}

struct NativeSidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let move: (Int) -> Void
    let submit: () -> Void
    /// Returns false when nothing else took the keyboard.
    let cancel: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = NativeLocalizedStrings.text("Find a conversation")
        field.setAccessibilityLabel(NativeLocalizedStrings.text("Find a conversation"))
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: NativeChatMetrics.interface); field.textColor = NSColor(NativeChatColors.muted)
        // The sidebar is dark in both themes.
        field.appearance = NSAppearance(named: .darkAqua)
        field.cell?.usesSingleLineMode = true; field.cell?.wraps = false; field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        let coordinator = context.coordinator
        field.gotKeyboard = { [weak coordinator] in coordinator?.report(true) }
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true, field.stringValue != text { field.stringValue = text }
    }
    static func dismantleNSView(_ field: Field, coordinator: Coordinator) { coordinator.report(false) }

    final class Field: NSTextField {
        var gotKeyboard: (() -> Void)?
        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { gotKeyboard?() }
            return accepted
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NativeSidebarSearchField
        init(_ parent: NativeSidebarSearchField) { self.parent = parent }
        /// The keyboard can move while SwiftUI is updating its views.
        func report(_ focused: Bool) {
            DispatchQueue.main.async { [self] in if parent.focused != focused { parent.focused = focused } }
        }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }
        func controlTextDidEndEditing(_ notification: Notification) { report(false) }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): if !parent.cancel() { control.window?.makeFirstResponder(nil) }
            default: return false
            }
            return true
        }
    }
}
