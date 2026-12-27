import Foundation

/// What the person is told when an action ends in another way than expected. Nothing they confirmed ends without a word.
extension NativeChatPreviewModel {
    /// `error` belongs to the open conversation, and loading it again clears it. Anything else becomes a notice that stays.
    func reportOutcome(_ text: String, in channelID: Int64, about: NativeSessionNotice.Subject? = nil) {
        guard selection != channelID || liveStatus != .live else { error = text; return }
        let name = channels.first { $0.id == channelID }.map { title($0) }
        showNotice(.init(kind: .delivery, text: name.map { NativeLocalizedStrings.objects("%@: %@", $0, text) } ?? text, leadsToChannelID: channelID, about: about))
    }

    /// For a request that was refused or never left.
    static func unchangedMessage(_ error: Error) -> String {
        refusalMessage(error) ?? NativeLocalizedStrings.text("Nothing was changed. Check the connection and try again.")
    }
}
