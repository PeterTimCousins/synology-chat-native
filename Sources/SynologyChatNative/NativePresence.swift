import SwiftUI

enum ChatPresence {
    case online, offline

    var label: String { NativeLocalizedStrings.text(self == .online ? "online" : "offline") }
}

extension ChatUser {
    /// Nil when there is nothing useful to say: integrations have no presence, and a
    /// deactivated person cannot come online.
    var presence: ChatPresence? {
        guard type != "bot", isAvailable else { return nil }
        switch status {
        case "online": return .online
        case "offline": return .offline
        default: return nil
        }
    }
}

/// A filled dot means online and a ring means offline, so the state never depends on colour alone.
struct NativePresenceDot: View {
    let presence: ChatPresence
    let size: CGFloat

    var body: some View {
        Group {
            if presence == .online { Circle().fill(NativeChatColors.success) }
            else { Circle().strokeBorder(NativeChatColors.muted, lineWidth: max(1.5, size * 0.22)) }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Draws the dot on an avatar. A gap is cut out of the avatar, so the dot stays clear on any row colour.
struct NativePresenceBadge: ViewModifier {
    let presence: ChatPresence?
    let avatarSize: CGFloat

    func body(content: Content) -> some View {
        if let presence {
            let dot = max(7, (avatarSize * 0.28).rounded())
            content
                .mask(NativePresenceGap(diameter: dot + 3, overhang: 3.5).fill(style: FillStyle(eoFill: true)))
                .overlay(alignment: .bottomTrailing) { NativePresenceDot(presence: presence, size: dot).offset(x: 2, y: 2) }
        } else {
            content
        }
    }
}

/// Marks the avatar of an encrypted conversation, which shows no presence, in the same corner.
struct NativeEncryptedBadge: ViewModifier {
    let encrypted: Bool
    let avatarSize: CGFloat

    func body(content: Content) -> some View {
        if encrypted {
            let mark = max(9, (avatarSize * 0.4).rounded())
            content
                .mask(NativePresenceGap(diameter: mark + 4, overhang: 4).fill(style: FillStyle(eoFill: true)))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "lock.fill").font(.system(size: mark, weight: .semibold)).foregroundColor(NativeChatColors.text)
                        .frame(width: mark, height: mark).offset(x: 2, y: 2).accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

/// Everything except a circle at the bottom trailing corner.
private struct NativePresenceGap: Shape {
    let diameter: CGFloat
    let overhang: CGFloat

    func path(in rect: CGRect) -> Path {
        // The hole reaches past the avatar. Outside it the mask has nothing to hide, so the extra area is harmless.
        var path = Path(rect.insetBy(dx: -diameter, dy: -diameter))
        path.addEllipse(in: CGRect(x: rect.maxX + overhang - diameter, y: rect.maxY + overhang - diameter, width: diameter, height: diameter))
        return path
    }
}

/// How an author is named next to something they wrote. This is presentation only: mentions,
/// search and matching must keep using the plain names.
enum ChatAuthorLabel {
    static func text(_ name: String, user: ChatUser?) -> String {
        guard let user else { return name }
        if !user.isAvailable { return NativeLocalizedStrings.object("%@ - Deactivated user", name) }
        if user.type == "bot" { return NativeLocalizedStrings.object("%@ [Bot]", name) }
        return name
    }
}

extension NativeChatPreviewModel {
    func directoryUser(_ id: Int64?) -> ChatUser? {
        guard let id else { return nil }
        return usersByID[id]
    }

    /// Read from the directory, which live events keep current. Lists loaded earlier may be out of date.
    func presence(_ userID: Int64?) -> ChatPresence? { directoryUser(userID)?.presence }

    /// The other person in an unencrypted one-to-one conversation. An encrypted one keeps its lock.
    func directPresence(_ channel: ChatChannel) -> ChatPresence? {
        guard channel.type == "anonymous", !channel.encrypted else { return nil }
        return sidebarUser(channel)?.presence
    }

    /// The deactivated person or bot that a conversation is named after.
    func deactivatedPeer(_ channel: ChatChannel) -> ChatUser? {
        guard channel.defaultTitle == nil else { return nil }
        let peer = channel.type == "chatbot" ? directoryUser(channel.creator_id) : channel.type == "anonymous" ? sidebarUser(channel) : nil
        return peer?.isAvailable == false ? peer : nil
    }

    /// The header names the state that the sidebar shows with italics only.
    func headerTitle(_ channel: ChatChannel) -> String {
        deactivatedPeer(channel).map { ChatAuthorLabel.text(title(channel), user: $0) } ?? title(channel)
    }

    func authorLabel(_ userID: Int64) -> String {
        ChatAuthorLabel.text(names[userID] ?? "User \(userID)", user: directoryUser(userID))
    }

    /// The spoken name of a sidebar row: its title, the person's state, then whether it is encrypted.
    func sidebarLabel(_ channel: ChatChannel) -> String {
        let state = deactivatedPeer(channel) != nil ? NativeLocalizedStrings.text("Deactivated user") : directPresence(channel)?.label
        return [title(channel), state, channel.encrypted ? NativeLocalizedStrings.text("Encrypted") : nil].compactMap { $0 }.joined(separator: ", ")
    }

    func mentionLabel(_ choice: ChatMentionChoice) -> String {
        let label = choice.accessibilityLabel(format: nameFormat)
        guard case .person(let person, _) = choice, let presence = presence(person.user_id) else { return label }
        return label + ", " + presence.label
    }
}

extension ChatQuickSwitchEntry {
    var isDeactivated: Bool { person?.isAvailable == false }
}

struct NativeAuthorName: View {
    @ObservedObject var model: NativeChatPreviewModel
    let userID: Int64

    var body: some View {
        Text(verbatim: model.authorLabel(userID)).italic(model.directoryUser(userID)?.isAvailable == false)
    }
}
