import AppKit
import SwiftUI

/// A command on its way to the server. Its text comes back to the composer if it does not succeed.
struct NativeSubmittedSlashCommand: Equatable {
    let id = UUID()
    let channelID: Int64
    /// Set when the command was typed in a thread.
    let rootID: Int64?
    let command: ChatSlashCommand
    let text: String
    let accountGeneration: Int
    /// Notices about this text, which end when the command has run.
    var settles: Set<UUID> = []
}

/// What an integration, or the server, answered to one command.
struct NativeSlashReply: Identifiable, Equatable {
    let id = UUID()
    let channelID: Int64
    let rootID: Int64?
    /// The command as typed, so that it is never lost while something newer is in the composer.
    let command: String
    let text: String
    var failed = false
}

extension NativeChatPreviewModel {
    /// A command reply is not in the history, so this is the only place to copy it from.
    func copyCommandReply(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(NativeComposerTokens.display(text, attributes: [:], mentionNames: mentionNames).string, forType: .string)
    }
    private static var keptSlashReplies: Int { 20 }

    func noteSlashReply(_ reply: NativeSlashReply) {
        slashReplies = (slashReplies + [reply]).suffix(Self.keptSlashReplies)
        // The person has usually gone on typing by the time the answer arrives.
        guard selection == reply.channelID, NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: reply.text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    func dismissSlashReply(_ id: UUID) { slashReplies.removeAll { $0.id == id } }

    /// A thread shows its own replies. The conversation shows all of them, because a command always runs there.
    func visibleSlashReplies(rootID: Int64?) -> [NativeSlashReply] {
        guard let selection, canRead(selection) else { return [] }
        return slashReplies.filter { $0.channelID == selection && (rootID == nil || $0.rootID == rootID) }
    }
    func runningSlashCommand(rootID: Int64?) -> NativeSubmittedSlashCommand? {
        submittedSlashCommand.flatMap { $0.channelID == selection && (rootID == nil || $0.rootID == rootID) ? $0 : nil }
    }
}

/// Command replies below the newest message. They are not part of the message history.
struct NativeSlashReplies: View {
    @ObservedObject var model: NativeChatPreviewModel
    var rootID: Int64? = nil
    @State private var contentHeight: CGFloat = 0
    private static let maximumHeight: CGFloat = 180

    var body: some View {
        let replies = model.visibleSlashReplies(rootID: rootID)
        if let running = model.runningSlashCommand(rootID: rootID) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verbatim: NativeLocalizedStrings.object("Running %@…", "/" + running.command.name))
                    .font(.nativeInterface).foregroundColor(NativeChatColors.muted)
            }
            .padding(.horizontal, 24).padding(.vertical, 8)
            .accessibilityElement(children: .combine)
        }
        if !replies.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(replies) { reply in
                            row(reply).id(reply.id)
                            if reply.id != replies.last?.id { Divider() }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        contentHeight = height
                        if let last = replies.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                .frame(height: min(contentHeight, Self.maximumHeight))
            }
            .background(NativeChatColors.surface)
            .accessibilityElement(children: .contain).accessibilityLabel("Command replies")
            Divider()
        }
    }

    private func row(_ reply: NativeSlashReply) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: reply.failed ? "exclamationmark.circle" : "terminal")
                .foregroundColor(reply.failed ? NativeChatColors.warning : NativeChatColors.accent).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    // As the composer showed it, with names instead of mention tokens.
                    Text(verbatim: NativeComposerTokens.display(reply.command, attributes: [:], mentionNames: model.mentionNames).string
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 12, weight: .medium, design: .monospaced)).lineLimit(3)
                    Text("Only visible to you").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize()
                }
                if reply.failed {
                    Text(verbatim: reply.text).font(.nativeInterface).fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(Array(ChatMessageFormatting.passages(ChatMessageFormatting.blocks(reply.text)).enumerated()), id: \.offset) { item in
                        NativeFormattedMessageBlock(block: item.element.block, following: item.element.following, mentions: model.mentionNames, hashtagLinks: false)
                    }
                }
            }.textSelection(.enabled)
            Spacer(minLength: 0)
            Button { model.copyCommandReply(reply.text) } label: { Image(systemName: "doc.on.doc").font(.system(size: 11)) }
                .buttonStyle(.plain).foregroundColor(NativeChatColors.muted)
                .help("Copy").accessibilityLabel("Copy command reply")
            Button { model.dismissSlashReply(reply.id) } label: { Image(systemName: "xmark").font(.system(size: 11)) }
                .buttonStyle(.plain).foregroundColor(NativeChatColors.muted)
                .help("Dismiss").accessibilityLabel("Dismiss command reply")
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .environment(\.openURL, OpenURLAction { url in
            guard model.connected, let web = ChatMessageLinks.webURL(url.absoluteString) else { return .discarded }
            NSWorkspace.shared.open(web)
            return .handled
        })
    }
}
