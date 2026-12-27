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
    static func format(_ style: Style, text: String, selection: NSRange, names: [Int64: String] = [:]) -> Result {
        let range = validRange(selection, in: text) ?? text.endIndex..<text.endIndex
        let draft = ChatComposerFormatContext.parse(text)
        let selected = NSRange(range, in: text)
        if let toggle = ChatComposerStyleToggle(style, text: text, draft: draft) { return toggle.toggled(selected) }
        func replace(_ range: Range<String.Index>, _ value: String, selectedOffset: Int, selectedLength: Int) -> Result {
            let prefix = String(text[..<range.lowerBound]); let suffix = String(text[range.upperBound...])
            return .init(text: prefix + value + suffix, selection: NSRange(location: prefix.utf16.count + selectedOffset, length: selectedLength))
        }
        if style == .codeBlock {
            if let span = draft.spans.filter({ $0.style == .codeBlock && $0.contains(selected) }).min(by: { $0.outer.length < $1.outer.length }) {
                return span.removing(from: text, selection: selected)
            }
            // Like a list or quote, a block takes complete lines, so that taking it off again restores the text.
            var lines = (text as NSString).lineRange(for: selected)
            if let ending = (text as NSString).substring(with: lines).last, ending.isNewline { lines.length -= String(ending).utf16.count }
            guard let linesRange = validRange(lines, in: text), ChatMessageFormatting.firstCodeFence(in: text[linesRange]) == nil else { return .init(text:text,selection:selection) }
            let separator = String(text[linesRange.lowerBound...].first(where: \.isNewline)
                ?? text[..<linesRange.lowerBound].last(where: \.isNewline) ?? "\n")
            let fence = "```"
            // Code is shown as typed, so a person's number would no longer turn into a name.
            let code = ChatMentions.naming(String(text[linesRange]), names: names,
                                           selection: NSRange(location: selected.location - lines.location, length: max(0, min(NSMaxRange(selected), NSMaxRange(lines)) - selected.location)))
            let result = replace(linesRange, fence + separator + code.text + separator + fence,
                                 selectedOffset: fence.utf16.count + separator.utf16.count + code.selection.location, selectedLength: code.selection.length)
            let block = NSRange(location: lines.location, length: code.text.utf16.count + 2 * (fence.utf16.count + separator.utf16.count))
            // An open fence before these lines would pair with the new one.
            guard ChatComposerFormatContext.parse(result.text).spans.contains(where: { $0.style == .codeBlock && $0.outer == block }) else { return .init(text:text,selection:selection) }
            return result
        }
        // Lists and quotes act on complete lines, even with a word selected.
        let ns = text as NSString
        let whole = ns.lineRange(for: selected)
        guard let linesRange = validRange(whole,in:text) else { return .init(text:text,selection:selection) }
        let source = String(text[linesRange]); let marker = style == .quote ? "> " : "* "
        let lines = ChatFormattingLine.split(source)
        let prefixes = lines.map { style.linePrefixLength(in: $0.text) }
        let remove = prefixes.allSatisfy { $0 > 0 }
        // Code shows every character as typed, so a list or quote mark would become part of it.
        guard remove || !draft.spans.contains(where: { $0.style == .codeBlock && NSIntersectionRange($0.outer, whole).length > 0 }) else { return .init(text:text,selection:selection) }
        // A line is a list item or a quote, not both, so one mark takes the place of the other.
        let replaced = lines.map { remove ? 0 : (style == .quote ? Style.bullet : .quote).linePrefixLength(in: $0.text) }
        let deltas = zip(prefixes, replaced).map { length, other in
            if remove { return -length }
            return length == 0 ? marker.utf16.count - other : 0
        }
        let transformed = lines.indices.map { index in
            let line = lines[index]
            let content = remove ? String(line.text.dropFirst(prefixes[index])) : prefixes[index] > 0 ? String(line.text) : marker + line.text.dropFirst(replaced[index])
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
