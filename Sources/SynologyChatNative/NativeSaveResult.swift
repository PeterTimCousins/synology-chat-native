import AppKit
import SwiftUI

extension NativeChatPreviewModel {
    func latestDownload(of post: ChatPost, since: Date) -> ChatDownloadRecord? {
        downloadHistory.first { $0.postID == post.id && $0.channelID == post.channel_id && $0.startedAt >= since && !downloadIsLocked($0) }
    }
}

/// What became of saving an attachment, beside its Save button. A viewer or a list covers the
/// notices of the conversation. Only saves that began while this was on screen are shown.
struct NativeSaveResult: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    @State private var since = Date()

    var body: some View {
        if let record = model.latestDownload(of: post, since: since) { NativeSaveResultLine(record: record, model: model) }
    }
}

private struct NativeSaveResultLine: View {
    @ObservedObject var record: ChatDownloadRecord
    let model: NativeChatPreviewModel

    var body: some View {
        if let text = record.resultText {
            HStack(spacing: 10) {
                Text(verbatim: text.text).font(.nativeDetail).foregroundColor(text.failed ? NativeChatColors.warning : NativeChatColors.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if record.state == .saved, record.available {
                    Button("Show in Finder") { Task { await model.openDownload(record.id, reveal: true) } }.controlSize(.small)
                }
                Spacer(minLength: 0)
            }.accessibilityElement(children: .contain)
        }
    }
}

extension ChatDownloadRecord {
    /// Nil while it runs, and after somebody stopped it.
    var resultText: (text: String, failed: Bool)? {
        switch state {
        case .failed: return failure.map { ($0, true) }
        case .saved:
            if let failure { return (failure, true) }
            guard available, let destination else { return nil }
            return (NativeLocalizedStrings.objects("Saved “%@” to %@.", destination.lastPathComponent,
                                                   destination.deletingLastPathComponent().lastPathComponent), false)
        case .choosing, .transferring, .verifying, .replaced, .cancelled: return nil
        }
    }
}

/// Cancel takes the place of Save, so the second half of a double-click on Save lands on it.
@MainActor enum NativeCancelSaveClick {
    static func isSecondOfDoubleClick(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .leftMouseDown || event.type == .leftMouseUp else { return false }
        return event.clickCount > 1
    }
    static func perform(_ cancel: () -> Void) {
        if !isSecondOfDoubleClick(NSApp?.currentEvent) { cancel() }
    }
}
