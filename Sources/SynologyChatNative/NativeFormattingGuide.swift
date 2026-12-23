import AppKit
import SwiftUI

struct NativeFormattingGuide: View {
    var pasteboard: NSPasteboard = .general
    @Environment(\.dismiss) private var dismiss
    @State private var copiedExample: String?

    private struct Example {
        let title: String
        let source: String
    }

    private let examples = [
        Example(title: "Bold", source: "*Important*"),
        Example(title: "Italic", source: "_In progress_"),
        Example(title: "Strikethrough", source: "~Postponed~"),
        Example(title: "Bulleted list", source: "* Tea\n* Coffee"),
        Example(title: "Quote", source: "> A reply"),
        Example(title: "Multiline quote", source: ">>>First line\nSecond line"),
        Example(title: "Inline code", source: "`status`"),
        Example(title: "Code block", source: "```\nlet ready = true\n```"),
        Example(title: "Labelled link", source: "<https://example.com|Website>")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Formatting guide").nativeDialogTitle()
                Spacer()
                NativeCloseButton { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Close formatting guide")
            }.nativeDialogBar()
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 18) {
                    Text("Format").frame(width: 100, alignment: .leading)
                    Text("Type this").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Result").frame(width: 130, alignment: .leading)
                }.font(.caption.weight(.semibold)).foregroundColor(NativeChatColors.muted)
                ForEach(examples, id: \.title) { example in
                    Divider()
                    HStack(spacing: 18) {
                        Text(LocalizedStringKey(example.title)).font(.nativeHeading)
                            .frame(width: 100, alignment: .leading)
                        Button {
                            pasteboard.clearContents()
                            if pasteboard.setString(example.source, forType: .string) {
                                copiedExample = example.title
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(verbatim: example.source)
                                    .font(.system(.callout, design: .monospaced))
                                Spacer(minLength: 0)
                                Image(systemName: copiedExample == example.title ? "checkmark" : "doc.on.doc")
                                    .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Copy \(example.title) example"))
                        .accessibilityValue(Text(verbatim: example.source))
                        .help(copiedExample == example.title ? "Copied" : "Copy example")
                        result(for: example)
                    }.accessibilityElement(children: .contain)
                }
            }.accessibilityElement(children: .contain)
                .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 570)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundColor(NativeChatColors.text)
        .background(NativeChatColors.canvas)
        .nativeChatAppearance()
    }

    private func result(for example: Example) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(ChatMessageFormatting.blocks(example.source).enumerated()), id: \.offset) { _, block in
                if block.kind == .code {
                    Text(verbatim: block.text.trimmingCharacters(in: .newlines))
                        .font(.system(.callout, design: .monospaced))
                        .padding(5).background(NativeChatColors.surface, in: RoundedRectangle(cornerRadius: 4))
                } else if block.kind == .paragraph {
                    Text(ChatMessageFormatting.inline(block.text, hashtagLinks: false).transformingAttributes(\.link) { link in
                        if link.value != nil {
                            link.replace(with: \.underlineStyle, value: .single)
                        }
                    }).foregroundColor(example.source.hasPrefix("<") ? NativeChatColors.accent : NativeChatColors.text)
                } else {
                    NativeFormattedMessageBlock(block: block, hashtagLinks: false)
                }
            }
        }.frame(width: 130, alignment: .leading)
    }
}
