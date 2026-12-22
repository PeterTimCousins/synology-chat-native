import Foundation

/// Treat event fields as literal data; unknown extensions must not hide the post.
struct ChatSystemEvent:Decodable {
    let value:ChatJSON
    init(from decoder:Decoder) throws { value = try ChatJSON(from:decoder) }
    var event:String? { value["event"]?.string }
    var effectiveUserID:Int64? { value["effective_user_id"]?.integer.flatMap { $0 > 0 ? $0 : nil } }
    /// The text a command returned. It is shown as an ordinary message.
    var commandResponse:String? {
        guard event == "command.resp",let text = value["extra"]?.string,!text.isEmpty else { return nil }
        return text
    }
    /// The two notices that ask someone to create their encryption password.
    var offersEncryptionSetup:Bool { event == "encrypt.notify" || event == "encrypt.enabled" }
    struct DeletedContent {
        let text: String
        let isFile: Bool
        let channelID: Int64?
        let encrypted: Bool

        init?(post: ChatJSON?, channel: ChatJSON?, isFile: Bool) {
            let owner = post?["channel_id"]?.integer
            let location = channel?["channel_id"]?.integer
            if let owner, let location, owner != location { return nil }
            let raw = isFile ? post?["file_props"]?["name"] : post?["message"]
            guard let text = raw?.string, !text.isEmpty else { return nil }
            self.text = text
            self.isFile = isFile
            channelID = owner ?? location
            encrypted = channel?["encrypted"] == .bool(true) || post?["props"]?["encrypted"] == .bool(true)
        }
    }

    func text(names:[Int64:String],viewerID:Int64? = nil,readDeletedContent:((DeletedContent)->String?)? = nil,replyAuthorID:Int64? = nil,language:NativeInterfaceLanguage = NativeInterfaceLanguageRuntime.current,bundle:Bundle? = nil)->String {
        func label(_ key:String)->String { NativeLocalizedStrings.text(key,language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle) }
        func one(_ key:String,_ value:String)->String { NativeLocalizedStrings.object(key,value,language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle) }
        func two(_ key:String,_ first:String,_ second:String)->String { NativeLocalizedStrings.objects(key,first,second,language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle) }
        func count(_ key:String,_ value:Int64)->String { NativeLocalizedStrings.count(key,value,language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle) }
        func name(_ id:Int64?)->String { guard let id,id > 0 else { return label("A member") };return names[id] ?? NativeLocalizedStrings.integer("User %lld",id,language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle) }
        let actor = name(value["trigger_user_id"]?.integer)
        let targets:[Int64]
        if case .array(let values) = value["target_user_ids"] { targets = values.compactMap(\.integer) } else { targets = [] }
        let people = targets.prefix(20).map { name($0) }.joined(separator:", ") + (targets.count > 20 ? count(" and %lld others",Int64(targets.count - 20)) : "")
        let hasActor = (value["trigger_user_id"]?.integer ?? 0) > 0
        let extra = value["extra"]
        // An access notice carries the conversation itself instead of wrapping it.
        let channel = event == "channel.revive" ? extra : extra?["channel"]
        let channelType = channel?["type"]?.string
        let isConversation = channelType == "anonymous" || channelType == "synobot"
        func locationName() -> String? {
            if channelType == "synobot" { return label("My Space") }
            if let title = channel?["name"]?.string, !title.isEmpty { return title }
            if let title = value["channel_name"]?.string, !title.isEmpty { return title }
            if channel?["channel_id"]?.integer == 1 { return label("General") }
            if channel?["channel_id"]?.integer == 2 { return label("Random") }
            if channelType == "anonymous", case .array(let members) = channel?["members"] {
                let ids = members.compactMap(\.integer).filter { $0 > 0 }
                let displayed = ids.count == 2 ? ids.filter { $0 != viewerID } : ids
                if !displayed.isEmpty { return displayed.map { name($0) }.joined(separator: ", ") }
            }
            return nil
        }
        func integration(_ named:String,_ unnamed:String) -> String {
            guard let nickname = extra?["nickname"]?.string,!nickname.isEmpty else { return one(unnamed,actor) }
            return two(named,actor,nickname)
        }
        switch event {
        case "channel.update":
            guard case .array(let updates) = value["extra"]?["update_info"] else { return label("Channel details changed.") }
            let descriptions = updates.compactMap { update -> String? in
                switch update["attr"]?.string {
                case "channel_name":return update["new"]?.string.map { one("Channel name changed to %@.",$0) }
                case "purpose":return update["new"]?.string.map { $0.isEmpty ? label("Channel purpose cleared.") : one("Channel purpose changed to %@.",$0) }
                case "type":return label("Conversation converted to a private channel.")
                default:return nil
                }
            }
            return descriptions.isEmpty ? label("Channel details changed.") : descriptions.joined(separator:" ")
        case "channel.join":
            guard !people.isEmpty else { return label("Channel membership changed.") }
            return hasActor ? two("%@ joined the channel, invited by %@.",people,actor) : one("%@ joined the channel.",people)
        case "channel.disjoin":
            guard !people.isEmpty else { return label("Channel membership changed.") }
            return hasActor ? two("%@ removed from the channel by %@.",people,actor) : one("%@ left the channel.",people)
        case "channel.guest.invited", "channel.guest.kicked":
            let invited = event == "channel.guest.invited"
            guard let guest = extra?["email"]?.string, !guest.isEmpty else {
                return one(invited ? "%@ invited a guest." : "%@ removed a guest.", actor)
            }
            return two(invited ? "%@ invited %@ as a guest." : "%@ removed guest %@.", actor, guest)
        case "channel.archive.channel":
            return label("This channel is being archived.")
        case "channel.archive.synobot":
            if let title = locationName() {
                return two(isConversation ? "%@ archived the conversation “%@”." : "%@ archived the channel “%@”.", actor, title)
            }
            return one(isConversation ? "%@ archived a conversation." : "%@ archived a channel.", actor)
        case "post.delete", "post.vote.delete":
            let post = extra?["post"]
            let poll = event == "post.vote.delete"
            let file = !poll && post?["type"]?.string == "file"
            let heading: String
            if let title = locationName() {
                let key: String
                if poll { key = isConversation ? "%@ deleted a poll in the conversation “%@”." : "%@ deleted a poll in the channel “%@”." }
                else if file { key = isConversation ? "%@ deleted a file in the conversation “%@”." : "%@ deleted a file in the channel “%@”." }
                else { key = isConversation ? "%@ deleted a message in the conversation “%@”." : "%@ deleted a message in the channel “%@”." }
                heading = two(key, actor, title)
            } else {
                heading = one(poll ? "%@ deleted a poll." : (file ? "%@ deleted a file." : "%@ deleted a message."), actor)
            }
            guard let content = DeletedContent(post: post, channel: channel, isFile: file) else { return heading }
            let excerpt: String?
            if let readDeletedContent { excerpt = readDeletedContent(content) }
            else { excerpt = content.encrypted ? nil : content.text }
            guard let excerpt, !excerpt.isEmpty else { return heading }
            return heading + "\n" + excerpt
        case "channel.kick":return locationName().map { one("You were removed from “%@”.",$0) } ?? label("You were removed from the channel.")
        case "encrypt.enabled":return label("You can now use encrypted conversations in Synology Chat. Only their members can read the messages. To start, set up your own encryption password.")
        case "encrypt.disabled":return label("Encryption has been turned off for Synology Chat, and all encrypted conversations have been closed.")
        case "encrypt.notify":return one("%@ invited you to use encrypted conversations. To start, set up your own encryption password.",actor)
        case "channel.rescue":return two("%@ repaired encrypted channel access for %@.",actor,people.isEmpty ? label("a member") : people)
        case "channel.revive":
            guard let title = locationName() else { return one("%@ restored your access to a conversation.",actor) }
            return two("%@ restored your access to “%@”. You can open it again.",actor,title)
        case "channel.close":
            let closed = locationName().map { one(isConversation ? "The conversation “%@” has been closed." : "The channel “%@” has been closed.",$0) }
                ?? label(isConversation ? "Conversation closed." : "Channel closed.")
            let person = hasActor ? actor : label("System User")
            let reason:String
            switch extra?["reason"]?.string {
            case "user_trigger":reason = one(isConversation ? "%@ closed the conversation." : "%@ closed the channel.",person)
            case "user_deleted":reason = one("User %@ was deleted.",person)
            case "admin_toggle":reason = label("An administrator did this.")
            case "all_user_broken":reason = label("None of its members can open it any more.")
            default:return closed
            }
            return closed + " " + reason
        case "user.broken":return one("%@ cannot open this channel until another member restores their access.",actor)
        case "user.forgot_password":return label("Your encryption key was reset.")
        case "user.delete":return integration("%@ deleted the integration %@.","%@ deleted an integration.")
        case "bot.set_disabled":
            return extra?["is_disabled"] == .bool(true) ? integration("%@ disabled the integration %@.","%@ disabled an integration.")
                : integration("%@ enabled the integration %@.","%@ enabled an integration.")
        case "bot.reset":return targets.first.map { one("%@ has been reset.",name($0)) } ?? label("An integration has been reset.")
        case "welcome.message":
            return (hasActor ? one("Hi %@,",actor) : label("Hi,")) + "\n"
                + label("This is your private space for drafting messages and keeping files or links you may need later.")
        case "welcome.nativeapp":return label("Synology Chat has desktop apps for Windows, Mac and Linux.")
        case "command.resp":return commandResponse ?? label("Conversation event.")
        case "thread.create":return one("%@ started a thread.",actor)
        case "comment.create":return one("%@ replied in a thread.",name(replyAuthorID))
        case "post.pin":return one("%@ pinned a message.",actor)
        case "post.unpin":return one("%@ unpinned a message.",actor)
        case "post.vote.close":return one("%@ closed a poll.",actor)
        case "post.vote.update":return one("%@ updated a poll.",actor)
        case "bot.add":return two("%@ added %@.",actor,people.isEmpty ? label("an integration") : people)
        case "bot.delete":return two("%@ removed %@.",actor,people.isEmpty ? label("an integration") : people)
        default:return label("Conversation event.")
        }
    }
}
struct ChatNoticeReference: Hashable {
    enum Kind: Hashable { case poll, pin, thread, reply }
    let kind: Kind
    let channelID: Int64
    let postID: Int64
    let threadID: Int64?

    func matches(_ post: ChatPost) -> Bool {
        guard post.channel_id == channelID, post.id == postID,
              kind != .poll || post.type == "vote", post.type != "vote" || post.props?.vote != nil else { return false }
        if kind == .reply {
            guard post.isReply, let parent = post.thread_id, parent > 0 else { return false }
            return threadID == nil || threadID == parent
        }
        return (post.isReply ? post.thread_id : nil) == threadID
    }
}

extension ChatPost {
    var noticeReference: ChatNoticeReference? {
        guard type == "system", channel_id > 0, (delete_at ?? 0) == 0, let event = system_props,
              let target = event.value["post_id"]?.integer, target > 0, target != id else { return nil }
        let kind: ChatNoticeReference.Kind
        switch event.event {
        case "post.vote.update", "post.vote.close": kind = .poll
        case "post.pin": kind = .pin
        case "thread.create": kind = .thread
        case "comment.create": kind = .reply
        default: return nil
        }
        if let channel = event.value["channel_id"], channel.integer != channel_id { return nil }
        var threadID: Int64?
        if let thread = event.value["thread_id"], thread != .null {
            guard let value = thread.integer, value >= 0 else { return nil }
            if kind == .reply && value == target { return nil }
            if value != 0 && value != target { threadID = value }
        }
        if kind == .thread && threadID != nil { return nil }
        return ChatNoticeReference(kind: kind, channelID: channel_id, postID: target, threadID: threadID)
    }

    var isReplyNotice: Bool { type == "system" && system_props?.event == "comment.create" }

    /// The person who acted. The server sends system messages from its own account.
    var displayAuthorID:Int64 { type == "system" ? system_props?.effectiveUserID ?? creator_id : creator_id }
    func systemEventText(names:[Int64:String],viewerID:Int64? = nil,readDeletedContent:((ChatSystemEvent.DeletedContent)->String?)? = nil,replyAuthorID:Int64? = nil,language:NativeInterfaceLanguage = NativeInterfaceLanguageRuntime.current,bundle:Bundle? = nil)->String {
        system_props?.text(names:names,viewerID:viewerID,readDeletedContent:readDeletedContent,replyAuthorID:replyAuthorID,language:language,bundle:bundle)
            ?? NativeLocalizedStrings.text("Conversation event.",language:language,bundle:bundle ?? NativeLocalizedStrings.resourceBundle)
    }
}
