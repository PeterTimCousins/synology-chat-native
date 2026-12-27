import AppKit
import SwiftUI

/// Web addresses in a channel or bot purpose. Only http and https addresses become links.
enum ChatPurposeLinks {
    /// The header is one line high, so line breaks become spaces.
    static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// The same text with its web addresses as links, or nil when there are none.
    static func attributed(_ text: String) -> AttributedString? {
        let links = ChatMessageLinks.detectedWebLinks(in: text)
        guard !links.isEmpty else { return nil }
        let result = NSMutableAttributedString(string: text)
        for link in links { result.addAttribute(.link, value: link.url, range: link.range) }
        return AttributedString(result)
    }
    /// Each address once, in the order it appears.
    static func destinations(_ text: String) -> [URL] {
        var seen = Set<URL>()
        return ChatMessageLinks.detectedWebLinks(in: text).map(\.url).filter { seen.insert($0).inserted }
    }
    static func action(_ open: @escaping (URL) -> Bool) -> OpenURLAction {
        OpenURLAction { destination in
            guard let url = ChatMessageLinks.webURL(destination.absoluteString) else { return .discarded }
            _ = open(url); return .handled
        }
    }
}

/// Purpose text whose web addresses open in the browser.
struct NativePurposeText: View {
    let text: String
    var open: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    var body: some View {
        Text(ChatPurposeLinks.attributed(text) ?? AttributedString(text))
            .environment(\.openURL, ChatPurposeLinks.action(open))
    }
}

/// The addresses in a purpose that is being edited, where the text itself cannot be clicked.
struct NativePurposeLinks: View {
    let text: String
    var open: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    var body: some View {
        ForEach(ChatPurposeLinks.destinations(text), id: \.self) { url in
            Button { _ = open(url) } label: { Label { Text(verbatim: url.absoluteString).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "link") } }
                .buttonStyle(.plain).font(.nativeDetail).foregroundColor(NativeChatColors.accent)
                .help(Text(verbatim: url.absoluteString))
                .accessibilityLabel(NativeLocalizedStrings.object("Open website: %@", url.absoluteString))
        }
    }
}

/// The line under the conversation title. It belongs to the title button, where links cannot be
/// clicked, so text with links is only measured here and drawn by `NativeHeaderPurposeLinks`.
struct NativeHeaderSubtitle: View {
    let text: String

    var body: some View {
        let line = ChatPurposeLinks.singleLine(text), linked = ChatPurposeLinks.attributed(line) != nil
        Text(verbatim: line).modifier(NativeHeaderSubtitleStyle()).opacity(linked ? 0 : 1)
            .anchorPreference(key: NativeHeaderSubtitleBounds.self, value: .bounds) { linked ? $0 : nil }
    }
}

private struct NativeHeaderSubtitleStyle: ViewModifier {
    static let fontSize: CGFloat = 11
    func body(content: Content) -> some View {
        content.font(.system(size: Self.fontSize)).foregroundColor(NativeChatColors.muted).lineLimit(1)
    }
}

private struct NativeHeaderSubtitleBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// The links in a subtitle. A text with links takes the clicks on all of its words, so without
/// this shape the words around a link would keep the title button from being clicked.
private struct NativeHeaderLinkArea: Shape {
    let line: String

    func path(in rect: CGRect) -> Path {
        let font = NSFont.systemFont(ofSize: NativeHeaderSubtitleStyle.fontSize)
        let layout = CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: [.font: font]))
        return Path { path in
            for link in ChatMessageLinks.detectedWebLinks(in: line) {
                let start = CTLineGetOffsetForStringIndex(layout, link.range.location, nil)
                let end = CTLineGetOffsetForStringIndex(layout, NSMaxRange(link.range), nil)
                let area = CGRect(x: rect.minX + min(start, end), y: rect.minY, width: abs(end - start), height: rect.height).intersection(rect)
                if !area.isEmpty { path.addRect(area) }
            }
        }
    }
}

/// Draws a subtitle with links over the title button, exactly where the button left room for it.
struct NativeHeaderPurposeLinks: ViewModifier {
    let text: String
    var open: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(NativeHeaderSubtitleBounds.self) { bounds in
            if let bounds {
                GeometryReader { space in
                    let frame = space[bounds], line = ChatPurposeLinks.singleLine(text)
                    NativePurposeText(text: line, open: open).modifier(NativeHeaderSubtitleStyle())
                        .contentShape(NativeHeaderLinkArea(line: line))
                        .frame(width: frame.width, height: frame.height, alignment: .leading)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
    }
}

/// The purpose editor of every channel form: several lines, with the characters counted.
struct NativePurposeField: View {
    let title: LocalizedStringKey
    @Binding var text: String
    let label: String
    var height: CGFloat = 64
    /// Lets a form turn off its default button, so Return starts a new line instead of submitting.
    var onFocus: (Bool) -> Void = { _ in }

    var body: some View {
        let count = text.utf16.count
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).font(.nativeHeading); Spacer()
                Text(NativeLocalizedStrings.count("%lld / 256", Int64(count))).font(.nativeDetail).foregroundColor(count > 256 ? NativeChatColors.warning : NativeChatColors.muted)
            }
            NativePurposeEditor(text: $text, label: label, onFocus: onFocus)
                .frame(height: height).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(NativeChatColors.separator))
        }
    }
}

/// SwiftUI's editor keeps Tab for itself, which would trap the keyboard in the middle of a form.
struct NativePurposeEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String
    var font = NSFont.preferredFont(forTextStyle: .body)
    var inset = NSSize(width: 4, height: 8)
    var onFocus: (Bool) -> Void = { _ in }
    @Environment(\.isEnabled) private var enabled

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(), view = Editor(frame: .zero)
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        view.isRichText = false; view.allowsUndo = true; view.drawsBackground = false
        view.font = font; view.textColor = .labelColor; view.insertionPointColor = .labelColor
        view.textContainerInset = inset
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false; view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.string = text; view.delegate = context.coordinator; view.setAccessibilityLabel(label)
        view.onFocus = { [weak coordinator = context.coordinator] focused in
            // Focus can move while SwiftUI is updating, when its state must not change.
            DispatchQueue.main.async { coordinator?.parent.onFocus(focused) }
        }
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = enabled
        if !view.hasMarkedText(), view.string != text { view.string = text; view.undoManager?.removeAllActions() }
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let view = scroll.documentView as? Editor else { return }
        view.delegate = nil; view.onFocus = nil
        let parent = coordinator.parent
        DispatchQueue.main.async { parent.onFocus(false) }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativePurposeEditor
        init(_ parent: NativePurposeEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, !view.hasMarkedText() else { return }
            parent.text = view.string
        }
        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !view.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.insertTab(_:)): view.window?.selectNextKeyView(nil); return true
            case #selector(NSResponder.insertBacktab(_:)): view.window?.selectPreviousKeyView(nil); return true
            default: return false
            }
        }
    }
    final class Editor: NSTextView {
        var onFocus: ((Bool) -> Void)?
        private let localUndo = UndoManager()
        override var undoManager: UndoManager? { localUndo }
        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { onFocus?(true) }
            return accepted
        }
        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { onFocus?(false) }
            return resigned
        }
    }
}
