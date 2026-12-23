import AppKit
import SwiftUI

/// A local explanation for something that happened outside this window. It stays until
/// it is dismissed or no longer true, and is never part of the message history.
struct NativeSessionNotice: Identifiable, Equatable {
    enum Kind: Equatable { case access, encryptionKey, connection, conversation, bot, signIn, upload, saved }
    let id = UUID()
    let kind: Kind
    let text: String
    /// Set when the notice belongs to one conversation.
    var channelID: Int64?
    /// A conversation to open from here. The notice is hidden while that conversation is open.
    var opensChannelID: Int64?
    /// A file that was saved. Good news goes away by itself.
    var downloadID: UUID?
}

extension NativeChatPreviewModel {
    var visibleNotices: [NativeSessionNotice] { sessionNotices.filter { ($0.channelID == nil || $0.channelID == selection) && ($0.opensChannelID == nil || $0.opensChannelID != selection) } }

    func showNotice(_ notice: NativeSessionNotice) {
        sessionNotices = sessionNotices.filter { $0.kind != notice.kind || $0.channelID != notice.channelID || $0.opensChannelID != notice.opensChannelID } + [notice]
    }
    /// The way back to unsent files is no longer needed once they are sent or discarded.
    func dismissSettledUploadNotices() {
        let settled = sessionNotices.filter { notice in
            guard notice.kind == .upload, let id = notice.opensChannelID, attachmentBatch?.channelID != id else { return false }
            return !uploads.jobs.contains { $0.batch.channelID == id && $0.state == .stopped }
        }.map(\.id)
        if !settled.isEmpty { sessionNotices.removeAll { settled.contains($0.id) } }
    }
    func dismissNotice(_ id: UUID) { sessionNotices.removeAll { $0.id == id } }
    func dismissNotices(_ kind: NativeSessionNotice.Kind) {
        if sessionNotices.contains(where: { $0.kind == kind }) { sessionNotices.removeAll { $0.kind == kind } }
    }
}

struct NativeSessionNotices: View {
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        ForEach(model.visibleNotices) { notice in
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: notice.kind == .saved ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundColor(notice.kind == .saved ? NativeChatColors.success : NativeChatColors.warning).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: notice.text).font(.nativeInterface).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if notice.kind == .bot {
                        Text("Only visible to you").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    }
                }
                Spacer(minLength: 0)
                if let download = notice.downloadID {
                    Button("Show in Finder") { Task { await model.openDownload(download, reveal: true) }; model.dismissNotice(notice.id) }.controlSize(.small)
                }
                if let channelID = notice.opensChannelID {
                    Button("Open conversation") {
                        model.dismissThread()
                        model.selectConversation(channelID)
                    }.controlSize(.small)
                }
                Button { model.dismissNotice(notice.id) } label: { Image(systemName: "xmark").font(.system(size: 11)) }
                    .buttonStyle(.plain).foregroundColor(NativeChatColors.muted)
                    .help("Dismiss").accessibilityLabel("Dismiss notice")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .accessibilityElement(children: .contain)
            .onAppear { announce(notice.text) }
            .task {
                guard notice.kind == .saved, (try? await Task.sleep(nanoseconds: 8_000_000_000)) != nil else { return }
                model.dismissNotice(notice.id)
            }
            Divider()
        }
    }

    /// The notice can appear while the insertion point is elsewhere.
    private func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
