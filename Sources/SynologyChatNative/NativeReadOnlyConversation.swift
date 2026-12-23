import AppKit
import SwiftUI

/// Why messages cannot be sent in a two-person or bot conversation. Everything
/// already in it stays readable.
struct NativeReadOnlyConversation: Equatable {
    enum Reason { case unavailable, noOutgoingURL }
    let reason: Reason
    let name: String

    var text: String {
        switch reason {
        case .unavailable:
            return NativeLocalizedStrings.object("%@ is no longer available, so messages cannot be sent here.", name)
        case .noOutgoingURL:
            return NativeLocalizedStrings.object("%@ cannot receive messages yet because its outgoing URL is not set up.", name)
        }
    }
}

extension NativeChatPreviewModel {
    /// Nil also means unknown: a conversation stays writable until its members and
    /// the directory have loaded, so opening one never flashes a disabled composer.
    func readOnlyConversation(_ channel: ChatChannel) -> NativeReadOnlyConversation? {
        let peerID: Int64
        if channel.type == "chatbot" {
            guard let bot = channel.creator_id else { return nil }
            peerID = bot
        } else if channel.type == "anonymous" {
            guard let me = userID, let members = channelMemberIDs[channel.id], members.count == 2,
                  let other = members.first(where: { $0 != me }) else { return nil }
            peerID = other
        } else { return nil }
        guard let peer = directory.first(where: { $0.user_id == peerID }) else {
            // A person who joined moments ago can be missing until the directory is read again.
            return directoryIsCurrent ? .init(reason: .unavailable, name: title(channel)) : nil
        }
        if peer.is_disabled == true || peer.deleted == true || (peer.delete_at ?? 0) > 0 {
            return .init(reason: .unavailable, name: displayName(peer))
        }
        return channel.type == "chatbot" && peer.has_url != true ? .init(reason: .noOutgoingURL, name: displayName(peer)) : nil
    }

    var selectedConversationIsWritable: Bool { selectedChannel.flatMap(readOnlyConversation) == nil }

    /// Saving, copying and downloading use `canAct(on:)`, because they stay available
    /// where nothing new can be sent.
    func canChange(_ post: ChatPost) -> Bool {
        canAct(on: post) && channels.first(where: { $0.id == post.channel_id }).flatMap(readOnlyConversation) == nil
    }

    /// Existing replies stay readable even when a new thread cannot be started.
    func canOpenOrStartThread(_ post: ChatPost) -> Bool {
        (post.comment_count ?? 0) > 0
            || channels.first(where: { $0.id == post.channel_id }).flatMap(readOnlyConversation) == nil
    }
}

/// Takes the composer's place. The unsent draft stays with its conversation.
struct NativeReadOnlyNotice: View {
    let conversation: NativeReadOnlyConversation
    let draft: String
    var showScheduledMessages: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(conversation.text, systemImage: "nosign")
                .font(.nativeInterface).fixedSize(horizontal: false, vertical: true)
            if !draft.isEmpty || showScheduledMessages != nil {
                HStack(spacing: 8) {
                    if !draft.isEmpty {
                        Text("Your draft is kept.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                        Button("Copy draft") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(draft, forType: .string)
                        }
                    }
                    if let showScheduledMessages { Button("Scheduled messages…", action: showScheduledMessages) }
                }.buttonStyle(NativeToolbarButtonStyle()).font(.system(size: 12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(NativeChatColors.separator))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("read-only-conversation")
    }
}
