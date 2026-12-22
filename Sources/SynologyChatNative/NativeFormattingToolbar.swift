import SwiftUI

extension ChatComposerEdit {
    enum Style: CaseIterable {
        case bold, italic, strike, code, quote, bullet, codeBlock
        var label: String {
            switch self {
            case .bold: return "Bold"
            case .italic: return "Italic"
            case .strike: return "Strikethrough"
            case .code: return "Inline code"
            case .quote: return "Quote"
            case .bullet: return "Bulleted list"
            case .codeBlock: return "Code block"
            }
        }
        var symbol: String {
            switch self {
            case .bold: return "bold"
            case .italic: return "italic"
            case .strike: return "strikethrough"
            case .code: return "chevron.left.forwardslash.chevron.right"
            case .quote: return "text.quote"
            case .bullet: return "list.bullet"
            case .codeBlock: return "curlybraces"
            }
        }
        func linePrefixLength(in line: Substring) -> Int {
            switch self {
            case .bullet: return line.hasPrefix("* ") ? 2 : 0
            case .quote:
                // A >>> block owns the remaining lines and has its own grammar.
                guard line.hasPrefix(">"), !line.hasPrefix(">>>") else { return 0 }
                return line.hasPrefix("> ") ? 2 : 1
            default: return 0
            }
        }
        var marker: String? {
            switch self { case .bold: return "*"; case .italic: return "_"; case .strike: return "~"; case .code: return "`"; default: return nil }
        }
    }
    static func format(_ style: Style, text: String, selection: NSRange) -> Result {
        var range = validRange(selection, in: text) ?? text.endIndex..<text.endIndex
        var original = String(text[range])
        if let edited = ChatComposerFormatContext.toggleParsedStyle(style, text: text, selection: selection) {
            return edited
        }
        let initiallySelectedLength = original.utf16.count
        var expandedMarkers = 0
        func replace(_ range: Range<String.Index>, _ value: String, selectedOffset: Int = 0, selectedLength: Int? = nil) -> Result {
            let prefix = String(text[..<range.lowerBound]); let suffix = String(text[range.upperBound...])
            return .init(text: prefix + value + suffix, selection: NSRange(location: prefix.utf16.count + selectedOffset, length: selectedLength ?? value.utf16.count))
        }
        if let marker = style.marker {
            // Preserve existing nested emphasis without inserting spaces between
            // delimiters. Keep the original inner content selected afterward.
            if marker != "`" {
                while let left = text[..<range.lowerBound].last, let right = text[range.upperBound...].first,
                      left == right, ["*", "_", "~"].contains(String(left)), String(left) != marker {
                    range = text.index(before:range.lowerBound)..<text.index(after:range.upperBound)
                    expandedMarkers += 1; original = String(text[range])
                }
            }
            // Clicking again while the inner text is selected removes its delimiters.
            if text[..<range.lowerBound].hasSuffix(marker), text[range.upperBound...].hasPrefix(marker) {
                let expanded = text.index(before: range.lowerBound)..<text.index(after: range.upperBound)
                return replace(expanded, original, selectedOffset:expandedMarkers,selectedLength:initiallySelectedLength)
            }
            let leading = String(original.prefix(while: \.isWhitespace))
            let core = original.trimmingCharacters(in: .whitespaces)
            let trailing = core.isEmpty ? "" : String(original.reversed().prefix(while: \.isWhitespace).reversed())
            if core.hasPrefix(marker), core.hasSuffix(marker), core.count >= 2 {
                return replace(range, leading + String(core.dropFirst().dropLast()) + trailing)
            }
            let before = leading.isEmpty && text[..<range.lowerBound].last.map { !$0.isWhitespace } == true ? " " : ""
            let after = trailing.isEmpty && text[range.upperBound...].first.map { !$0.isWhitespace } == true ? " " : ""
            let value = before + leading + marker + core + marker + trailing + after
            return replace(range, value, selectedOffset: before.utf16.count + leading.utf16.count + marker.utf16.count + expandedMarkers, selectedLength: max(0,core.utf16.count - expandedMarkers * 2))
        }
        if style == .codeBlock {
            if text[..<range.lowerBound].hasSuffix("```\n"), text[range.upperBound...].hasPrefix("\n```") {
                return replace(text.index(range.lowerBound,offsetBy:-4)..<text.index(range.upperBound,offsetBy:4),original)
            }
            guard ChatMessageFormatting.firstCodeFence(in: original[...]) == nil else { return .init(text:text,selection:selection) }
            let previous = text[..<range.lowerBound].last
            let next = text[range.upperBound...].first
            let separator = String(text[range.lowerBound...].first(where: \.isNewline)
                ?? text[..<range.lowerBound].last(where: \.isNewline) ?? "\n")
            let before = previous?.isNewline == false ? separator : ""
            let after = next?.isNewline == false ? separator : ""
            let fence = "```"
            let body = before + fence + separator + original + separator + fence + after
            return replace(range, body, selectedOffset: before.utf16.count + fence.utf16.count + separator.utf16.count,
                           selectedLength: original.utf16.count)
        }
        // Lists and quotes act on complete lines, even with a word selected.
        let ns = text as NSString
        let whole = ns.lineRange(for: NSRange(range,in:text))
        guard let linesRange = validRange(whole,in:text) else { return .init(text:text,selection:selection) }
        let source = String(text[linesRange]); let marker = style == .quote ? "> " : "* "
        let lines = ChatFormattingLine.split(source)
        let prefixes = lines.map { style.linePrefixLength(in: $0.text) }
        let remove = prefixes.allSatisfy { $0 > 0 }
        let deltas = prefixes.map { length in
            if remove { return -length }
            return length == 0 ? marker.utf16.count : 0
        }
        let transformed = zip(lines, deltas).map { line, delta in
            let content = delta > 0 ? marker + line.text : String(line.text.dropFirst(-delta))
            return content + line.ending
        }.joined()
        func mapped(_ position: Int) -> Int {
            var old = 0, new = 0
            for (line, delta) in zip(lines, deltas) {
                let length = line.text.utf16.count
                if position <= old + length {
                    return new + max(0, position - old + delta)
                }
                let width = length + line.ending.utf16.count
                old += width
                new += width + delta
            }
            return transformed.utf16.count
        }
        let selected = NSRange(range,in:text)
        let start = mapped(selected.location - whole.location)
        let end = mapped(NSMaxRange(selected) - whole.location)
        return replace(linesRange,transformed,selectedOffset:start,selectedLength:max(0,end-start))
    }
}

struct NativeFormattingToolbar: View {
    let text: String
    let selection: NSRange
    let editorTarget: NativeComposerText.EditorTarget
    @Binding var focused: Bool
    @State private var showsGuide = false
    @State private var restoreEditorFocus = false

    var body: some View {
        let active = ChatComposerFormatContext.activeStyles(text:text,selection:selection)
        HStack(spacing: 3) {
            ForEach(ChatComposerEdit.Style.allCases, id: \.self) { style in
                Button {
                    editorTarget.format(style)
                } label: { Image(systemName:style.symbol) }
                    .buttonStyle(NativeToolbarButtonStyle(selected:active.contains(style)))
                    .accessibilityLabel(style.label + " selection")
                    .accessibilityAddTraits(active.contains(style) ? [.isSelected] : [])
                    .help(style.label + (style == .bold ? " (⌘B)" : style == .italic ? " (⌘I)" : style == .codeBlock ? " (⌘⇧C)" : ""))
                if style == .code {
                    Rectangle().fill(NativeChatColors.separator).frame(width:1,height:14).padding(.horizontal,5).accessibilityHidden(true)
                }
            }
            Spacer(minLength:0)
            Button {
                restoreEditorFocus = focused
                showsGuide = true
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(NativeToolbarButtonStyle())
            .accessibilityLabel("Formatting guide").help("Formatting guide")
            .sheet(isPresented: $showsGuide, onDismiss: {
                if restoreEditorFocus { focused = true }
            }) { NativeFormattingGuide() }
        }.accessibilityElement(children:.contain).accessibilityLabel("Message formatting")
    }
}
