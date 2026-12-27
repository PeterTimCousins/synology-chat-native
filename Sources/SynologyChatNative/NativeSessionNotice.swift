import AppKit
import SwiftUI

/// A local explanation for something that happened outside this window. It stays until
/// it is dismissed or no longer true, and is never part of the message history.
struct NativeSessionNotice: Identifiable, Equatable {
    enum Kind: Equatable { case access, encryptionKey, connection, conversation, bot, signIn, upload, saved, notifications, delivery }
    /// What a failure is about. Only the success of exactly this removes its notice.
    enum Subject: Hashable {
        case text(NativeDeliveryChecks.Place), sticker(NativeDeliveryChecks.Place, String)
        case deletion(Int64), reaction(Int64, String), preview(Int64, Int), pollClosing(Int64)
    }
    let id = UUID()
    let kind: Kind
    let text: String
    /// Set when the notice belongs to one conversation.
    var channelID: Int64?
    /// A conversation to open from here. The notice is hidden while that conversation is open.
    var opensChannelID: Int64?
    /// Like `opensChannelID`, but the notice also stays in that conversation until it is dismissed.
    var leadsToChannelID: Int64?
    /// A file that was saved. Good news goes away by itself.
    var downloadID: UUID?
    /// The server ended this sign-in, so only a new one helps.
    var offersSignIn = false
    /// A reply written in this notification was not sent. Its text is a draft there.
    var reply: ChatNotificationDestination?
    var about: Subject?

    /// A newer notice takes the place of an older one about the same matter. Another failure never erases one.
    func replaces(_ old: NativeSessionNotice) -> Bool {
        guard kind == old.kind, channelID == old.channelID, opensChannelID == old.opensChannelID,
              leadsToChannelID == old.leadsToChannelID, reply == old.reply, about == old.about else { return false }
        return about != nil || ![.delivery, .upload].contains(kind) || text == old.text
    }
}

extension NativeChatPreviewModel {
    var visibleNotices: [NativeSessionNotice] { sessionNotices.filter { ($0.channelID == nil || $0.channelID == selection) && ($0.opensChannelID == nil || $0.opensChannelID != selection) } }

    func showNotice(_ notice: NativeSessionNotice) {
        sessionNotices = sessionNotices.filter { !notice.replaces($0) } + [notice]
    }
    /// Unsent text goes back to its composer, so whatever takes the text from there settles these notices once it is sent.
    func textNotices(at place: NativeDeliveryChecks.Place) -> [NativeSessionNotice] {
        sessionNotices.filter { notice in
            notice.about == .text(place) || notice.reply.map { $0.channelID == place.channelID && $0.threadID == place.rootID } == true
        }
    }
    func removeNotices(_ ids: Set<UUID>) {
        if sessionNotices.contains(where: { ids.contains($0.id) }) { sessionNotices.removeAll { ids.contains($0.id) } }
    }
    func settleNotice(about subject: NativeSessionNotice.Subject) {
        removeNotices(Set(sessionNotices.filter { $0.about == subject }.map(\.id)))
    }
    /// The way back to unsent files is no longer needed once they are sent or discarded.
    func dismissSettledUploadNotices() {
        let settled = sessionNotices.filter { notice in
            guard notice.kind == .upload, let id = notice.opensChannelID, attachmentBatch?.channelID != id else { return false }
            return !uploads.jobs.contains { $0.batch.channelID == id && $0.state == .stopped }
        }.map(\.id)
        if !settled.isEmpty { sessionNotices.removeAll { settled.contains($0.id) } }
    }
    func dismissNotice(_ id: UUID) {
        if sessionNotices.contains(where: { $0.id == id && $0.kind == .notifications }) { declineNotifications() }
        sessionNotices.removeAll { $0.id == id }
    }
    func dismissNotices(_ kind: NativeSessionNotice.Kind) {
        if sessionNotices.contains(where: { $0.kind == kind }) { sessionNotices.removeAll { $0.kind == kind } }
    }
}

struct NativeSessionNotices: View {
    @ObservedObject var model: NativeChatPreviewModel
    var signIn: (() -> Void)? = nil

    var body: some View {
        ForEach(model.visibleNotices) { notice in
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: Self.symbol(notice.kind)).foregroundColor(Self.color(notice.kind)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: notice.text).font(.nativeInterface).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if notice.kind == .bot {
                        Text("Only visible to you").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    }
                }
                Spacer(minLength: 0)
                if notice.kind == .notifications {
                    Button("Turn on notifications") { Task { await model.toggleNotifications() } }.controlSize(.small)
                }
                if notice.offersSignIn, let signIn {
                    Button("Sign in…", action: signIn).controlSize(.small).disabled(model.sending || model.connecting)
                }
                if let download = notice.downloadID {
                    Button("Show in Finder") { Task { await model.openDownload(download, reveal: true) }; model.dismissNotice(notice.id) }.controlSize(.small)
                }
                if let channelID = notice.opensChannelID ?? notice.leadsToChannelID, channelID != model.selection,
                   model.channels.contains(where: { $0.id == channelID }) {
                    Button("Open conversation") {
                        model.dismissThread()
                        model.selectConversation(channelID)
                    }.controlSize(.small)
                }
                if let reply = notice.reply, model.selection != reply.channelID || model.threadRoot?.id != reply.threadID {
                    Button("Open conversation") { model.receiveNotification(reply) }.controlSize(.small)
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

    private static func symbol(_ kind: NativeSessionNotice.Kind) -> String {
        switch kind { case .saved: return "checkmark.circle"; case .notifications: return "bell.badge"; default: return "exclamationmark.circle" }
    }
    private static func color(_ kind: NativeSessionNotice.Kind) -> Color {
        switch kind { case .saved: return NativeChatColors.success; case .notifications: return NativeChatColors.accent; default: return NativeChatColors.warning }
    }

    /// The notice can appear while the insertion point is elsewhere.
    private func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
