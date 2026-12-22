import Foundation

/// What the header, the member list and the browsers say about a channel or conversation.
extension NativeChatPreviewModel {
    /// The line under a conversation's title: its purpose, or what kind of conversation it is.
    func conversationDescription(_ channel: ChatChannel) -> String {
        // A bot conversation has no purpose of its own. The bot's is kept in the directory.
        let purpose = channel.type == "chatbot" ? directoryUser(channel.creator_id)?.chatbot_props?.purposeText
            : channel.purpose?.trimmingCharacters(in: .whitespacesAndNewlines)
        let category: String
        switch channel.type {
        case "public": category = NativeLocalizedStrings.text("Public channel")
        case "private": category = NativeLocalizedStrings.text("Private channel")
        case "synobot": category = NativeLocalizedStrings.text("Your private space")
        case "chatbot": category = NativeLocalizedStrings.text("Bot conversation")
        default: category = NativeLocalizedStrings.text((channelMemberIDs[channel.id]?.count ?? channel.total_member_count ?? 0) > 2 ? "Group conversation" : "Direct message")
        }
        let description = purpose?.isEmpty == false ? purpose! : category
        return channel.encrypted ? NativeLocalizedStrings.object("Encrypted · %@", description) : description
    }

    /// The number beside the members button: people who can still use Chat, as in the official client.
    /// Nil until the server has named the members. Nothing is requested for this number.
    func headerMemberCount(_ channel: ChatChannel) -> Int? {
        let ids: [Int64]?
        switch channel.type {
        case "public", "private": ids = trustsListedMembers ? channel.namedMembers(including: userID) : nil
        // Two people need no number.
        case "anonymous": ids = channelMemberIDs[channel.id].flatMap { $0.count > 2 ? $0 : nil }
        default: ids = nil
        }
        return ids?.filter { directoryUser($0)?.isAvailable == true }.count
    }

    /// Nil when nobody is named: 0 is not a person, and an unknown one has no name to show.
    func creatorCaption(_ id: Int64?, namesSystem: Bool = false) -> String? {
        guard let id else { return nil }
        if id == 0 { return namesSystem ? NativeLocalizedStrings.object("Created by %@", NativeLocalizedStrings.text("System User")) : nil }
        return names[id].map { NativeLocalizedStrings.object("Created by %@", $0) }
    }

    /// When a quick switcher entry was last active. Nil when nothing has happened there.
    func lastActivity(_ entry: ChatQuickSwitchEntry, now: Date = Date()) -> String? {
        entry.orderTime > 0 ? threadPostTime(Date(timeIntervalSince1970: entry.orderTime / 1000), now: now) : nil
    }

    /// The name of a guest who has registered. The invitation itself knows only an email address.
    func guestName(_ guest: ChatChannelGuest) -> String? {
        guard guest.user_id > 0, let user = directoryUser(guest.user_id) else { return nil }
        let name = nameFormat.display(user, shortGuest: true)
        return name.caseInsensitiveCompare(guest.email) == .orderedSame ? nil : name
    }
    func guestMatches(_ guest: ChatChannelGuest, _ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || guest.email.localizedCaseInsensitiveContains(query)
            || (guest.user_id > 0 ? directoryUser(guest.user_id) : nil).map { ChatNameFormat.matches($0, query: query) } == true
    }
}

extension ChatChannel {
    /// The symbol of a named channel. Encrypted channels must not look like ordinary private ones.
    var channelSymbol: String { encrypted ? "lock.shield" : type == "private" ? "lock" : "number" }

    /// A named channel's members from the conversation list, or nil when it does not name them all.
    func namedMembers(including owner: Int64?) -> [Int64]? {
        guard ["public", "private"].contains(type), let owner, let ids = members?.ids, ids.contains(owner),
              ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count, (total_member_count ?? 0) <= ids.count else { return nil }
        return ids
    }
}

enum ChatMemberRemoval {
    /// Why nobody was removed, or nil when the server may have carried out the request.
    static func refusal(_ error: Error) -> String? {
        if let error = error as? ChatAPIError { return error.isDefiniteRefusal ? error.message() : nil }
        guard let error = error as? ChatTransferError, !error.deliveryNeedsReview else { return nil }
        return error.message
    }
}
