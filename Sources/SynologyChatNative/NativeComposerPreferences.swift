import SwiftUI

/// Saved on this Mac. Composers and Settings read the same stored value, so a
/// change applies at once to every open composer.
extension NativeDesktopPreferences {
    nonisolated static let returnSendsKey = "nativeDesktop.returnSendsMessage"
    /// As in other chat apps. A choice made in Settings is kept.
    nonisolated static let returnSendsByDefault = true
    nonisolated static let checksSpellingKey = "nativeDesktop.checksSpelling"
    /// Off until chosen in the Edit menu, so that code and names are sent as typed.
    nonisolated static let correctsSpellingKey = "nativeDesktop.correctsSpelling"
    nonisolated static let smartQuotesKey = "nativeDesktop.smartQuotes"
    nonisolated static let smartDashesKey = "nativeDesktop.smartDashes"
}

struct NativeComposerSettings: View {
    @AppStorage(NativeDesktopPreferences.returnSendsKey) private var returnSends = NativeDesktopPreferences.returnSendsByDefault
    @AppStorage(NativeDesktopPreferences.checksSpellingKey) private var checksSpelling = true

    var body: some View {
        NativeSettingsSection("Writing") {
            NativeSettingsSwitch("Return sends the message", isOn: $returnSends)
            NativeSettingsNote(returnSends ? "Shift-Return starts a new line." : "Return starts a new line. ⌘ Return sends.")
            Divider().overlay(NativeChatColors.separator)
            NativeSettingsSwitch("Check spelling while typing", isOn: $checksSpelling)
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
