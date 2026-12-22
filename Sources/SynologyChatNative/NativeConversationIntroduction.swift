import SwiftUI

/// What the first screen of a conversation says about it.
enum ChatConversationIntroduction: Equatable {
    struct Tip: Equatable, Identifiable {
        let symbol: String
        let text: String
        var id: String { symbol }
    }

    /// A description of the conversation, or the note a bot's owner wrote.
    case text(String)
    case tips([Tip])
}

extension NativeChatPreviewModel {
    func introduction(_ channel: ChatChannel) -> ChatConversationIntroduction {
        if channel.type == "synobot" {
            return .tips([
                .init(symbol: "lock", text: NativeLocalizedStrings.text("This is your private space for drafting messages and keeping files or links you may need later.")),
                .init(symbol: "number", text: NativeLocalizedStrings.text("Type # and a word to tag a message, so you can find it again.")),
                .init(symbol: "at", text: NativeLocalizedStrings.text("Type @ and a name to mention someone in any conversation.")),
                .init(symbol: "square.stack.3d.up", text: NativeLocalizedStrings.text("Pinned messages, files and links are in the toolbar above.")),
                .init(symbol: "terminal", text: NativeLocalizedStrings.text("Type /nickname to change your display name, /myphoto to change your photo, or /help to open Chat Help."))
            ])
        }
        if channel.type == "chatbot" {
            // Read the note from the live directory, so an edited note appears without reopening the conversation.
            if let note = directoryUser(channel.creator_id)?.chatbot_props?.note { return .text(note) }
            return .text(readOnlyConversation(channel) == nil ? NativeLocalizedStrings.text("You can now send messages to this bot.")
                : NativeLocalizedStrings.object("This is a conversation between you and %@.", title(channel)))
        }
        return .text(description(channel))
    }

    private func description(_ channel: ChatChannel) -> String {
        let name = title(channel)
        if channel.type == "anonymous" {
            if channel.encrypted { return NativeLocalizedStrings.text("This is an encrypted conversation. Only its members can read the messages.") }
            guard let members = channelMemberIDs[channel.id], members.contains(where: { $0 != userID }) else {
                return NativeLocalizedStrings.text("This is the start of the conversation.")
            }
            return NativeLocalizedStrings.object(members.filter { $0 != userID }.count == 1
                ? "This is a conversation between you and %@." : "This is a group conversation between you and %@.", name)
        }
        if !channel.encrypted, channel.id == 1 {
            return NativeLocalizedStrings.object("“%@” is a public channel for everyone. Use it for announcements and general messages.", name)
        }
        if !channel.encrypted, channel.id == 2 {
            return NativeLocalizedStrings.object("“%@” is a public channel for casual conversations between colleagues.", name)
        }
        let kind: String
        if channel.encrypted { kind = "“%@” is an encrypted channel. People join by invitation, and only members can read the messages." }
        else if channel.type == "private" { kind = "“%@” is a private channel. People join by invitation." }
        else { kind = "“%@” is a public channel. Anyone can join." }
        let text = NativeLocalizedStrings.object(kind, name)
        guard let created = channel.create_at, created.isFinite, created > 0 else { return text }
        return text + " " + NativeLocalizedStrings.object("It was created on %@.", formattedDate(Date(timeIntervalSince1970: created / 1000), dateOnly: true))
    }
}

/// A short block above the very first message.
struct NativeConversationIntroduction: View {
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        if let channel = model.selectedChannel {
            VStack(alignment: .leading, spacing: 8) {
                Text("Hello there!").font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                switch model.introduction(channel) {
                case .text(let text):
                    Text(verbatim: text).foregroundColor(NativeChatColors.muted).textSelection(.enabled)
                case .tips(let tips):
                    ForEach(tips) { tip in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: tip.symbol).frame(width: 18).foregroundColor(NativeChatColors.muted).accessibilityHidden(true)
                            Text(verbatim: tip.text).foregroundColor(NativeChatColors.muted)
                        }
                    }
                }
                Divider().overlay(NativeChatColors.separator).padding(.top, 4)
            }
            .font(.system(size: 13))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
        }
    }
}

/// Shown where the first message will appear.
struct NativeEmptyConversationText: View {
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        Text(NativeLocalizedStrings.text(model.selectedConversationIsWritable ? "No messages yet. Say hello below." : "No messages yet."))
            .font(.system(size: 13)).foregroundColor(NativeChatColors.muted)
    }
}
