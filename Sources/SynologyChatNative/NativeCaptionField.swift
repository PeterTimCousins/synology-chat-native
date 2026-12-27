import SwiftUI

/// A file caption or snippet description. It offers the same names, hashtags and
/// emoji as a message, but never commands. Return starts a new line unless the dialog sends with it.
struct NativeCaptionField: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channelID: Int64
    let rootID: Int64?
    @Binding var text: String
    var focused: Binding<Bool>
    let placeholder: LocalizedStringKey
    let label: String
    var insertsPlainNames = false
    var submit: (() -> Void)? = nil
    var returnAlwaysSubmits = false
    /// Escape closes suggestions first, then the dialog that owns this field.
    let cancel: () -> Void
    @State private var selection = NSRange(location: NSNotFound, length: 0)
    @State private var editorTarget = NativeComposerText.EditorTarget()

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder).font(.system(size: 14)).foregroundColor(NativeChatColors.muted)
                    .padding(.leading, 9).padding(.top, 4)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            NativeAutocompleteComposer(model: model, channelID: channelID, rootID: rootID, text: $text, selection: $selection,
                                       focused: focused, label: label,
                                       help: NativeLocalizedStrings.text("Type @ to mention someone. Press Tab to move to the next control."),
                                       minimumHeight: 28, maximumHeight: 84, automaticallySizes: true,
                                       isCaption: true, insertsPlainNames: insertsPlainNames, onCancel: cancel, onSubmit: submit, returnAlwaysSubmits: returnAlwaysSubmits, editorTarget: editorTarget)
        }
        .padding(6)
        .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(NativeChatColors.separator))
    }
}

/// A caption that can no longer be edited, with mentions shown as names.
struct NativeCaptionText: View {
    @ObservedObject var model: NativeChatPreviewModel
    let text: String

    var body: some View {
        Text(ChatMessageFormatting.inline(text, mentions: model.mentionNames, hashtagLinks: false))
            .font(.nativeInterface).foregroundColor(NativeChatColors.muted).lineLimit(3)
            // Web addresses open from the sent message, where each one is checked first.
            .environment(\.openURL, OpenURLAction { _ in .discarded })
    }
}
