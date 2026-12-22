import SwiftUI

/// Saved on this Mac. Composers and Settings read the same stored value, so a
/// change applies at once to every open composer.
extension NativeDesktopPreferences {
    nonisolated static let returnSendsKey = "nativeDesktop.returnSendsMessage"
    /// As in other chat apps. A choice made in Settings is kept.
    nonisolated static let returnSendsByDefault = true
    nonisolated static let checksSpellingKey = "nativeDesktop.checksSpelling"
}

struct NativeComposerSettings: View {
    @AppStorage(NativeDesktopPreferences.returnSendsKey) private var returnSends = NativeDesktopPreferences.returnSendsByDefault
    @AppStorage(NativeDesktopPreferences.checksSpellingKey) private var checksSpelling = true

    var body: some View {
        row("Return sends the message", isOn: $returnSends)
        Text(returnSends
             ? "Return sends a message or saves an edit. Shift-Return starts a new line."
             : "Return starts a new line. ⌘ Return sends a message or saves an edit.")
            .font(.caption).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
        Divider().overlay(NativeChatColors.separator)
        row("Check spelling while typing", isOn: $checksSpelling)
    }

    private func row(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.callout.weight(.medium))
            Spacer()
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

/// Names the key that currently sends from the composer above it.
struct NativeReturnKeyHint: View {
    enum Action { case send, reply }
    let action: Action
    @AppStorage(NativeDesktopPreferences.returnSendsKey) private var returnSends = NativeDesktopPreferences.returnSendsByDefault

    static func text(_ action: Action, returnSends: Bool) -> String {
        switch (action, returnSends) {
        case (.send, false): return NativeLocalizedStrings.text("⌘ Return to send")
        case (.send, true): return NativeLocalizedStrings.text("Return to send")
        case (.reply, false): return NativeLocalizedStrings.text("⌘ Return to reply")
        case (.reply, true): return NativeLocalizedStrings.text("Return to reply")
        }
    }

    var body: some View {
        let hint = Self.text(action, returnSends: returnSends)
        ViewThatFits(in: .horizontal) {
            Text(verbatim: hint).fixedSize()
            Text(verbatim: returnSends ? "↩" : "⌘↩").accessibilityLabel(Text(verbatim: hint))
        }
        .help(returnSends ? NativeLocalizedStrings.text("Shift-Return starts a new line") : hint)
    }
}
