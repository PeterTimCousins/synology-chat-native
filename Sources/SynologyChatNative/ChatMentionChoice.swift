import Foundation

enum ChatMentionChoice: Identifiable {
    case person(ChatUser, inConversation: Bool), channel, here

    var outsideConversation: Bool {
        if case .person(_, let inConversation) = self { return !inConversation }
        return false
    }

    private var presence: String {
        if case .person(let user, _) = self { return user.status ?? "" }
        return ""
    }

    var id: String {
        switch self {
        case .person(let user, _): return "@u:\(user.user_id)"
        case .channel: return "@channel"
        case .here: return "@here"
        }
    }

    func text(encrypted: Bool) -> String {
        if encrypted, case .person(let user, _) = self {
            if let username = user.username, !username.isEmpty { return "@" + username }
            return "@" + user.nickname
        }
        return id
    }

    func labels(format: ChatNameFormat) -> (name: String, detail: String?) {
        switch self {
        case .channel: return (id, "Everyone in this conversation")
        case .here: return (id, "Online members")
        case .person(let user, _):
            let name = format.display(user)
            if let username = user.username, !username.isEmpty, username != name { return (name, "@" + username) }
            return (name, format.additional(user))
        }
    }

    func accessibilityLabel(format: ChatNameFormat) -> String {
        let label = labels(format: format)
        return "Mention " + [label.name, label.detail, outsideConversation ? "Outside this conversation" : nil].compactMap { $0 }.joined(separator: ", ")
    }

    static func eligible(_ user: ChatUser, isMember: Bool) -> Bool {
        let knownHuman = user.human_type == "dsm" || user.human_type == "guest"
        return user.user_id > 0 && user.type == "human" && (knownHuman || (user.human_type == nil && isMember))
            && user.isAvailable
    }

    static func allowsGroups(in channel: ChatChannel, memberCount: Int?) -> Bool {
        !channel.encrypted && channel.type != "chatbot" && !(channel.type == "anonymous" && (memberCount == nil || memberCount == 2))
    }

    static func choices(in channel: ChatChannel, memberIDs: Set<Int64>, users: [ChatUser]) -> [Self] {
        guard channel.is_joined != false, channel.is_closed != true else { return [] }
        let people = users.filter { user in
            eligible(user, isMember: memberIDs.contains(user.user_id))
                && (!channel.encrypted || !(user.username ?? "").isEmpty || !user.nickname.isEmpty)
        }.sorted {
            if ($0.status ?? "") != ($1.status ?? "") { return ($0.status ?? "") > ($1.status ?? "") }
            let order = ($0.username ?? "").localizedCaseInsensitiveCompare($1.username ?? "")
            return order == .orderedSame ? $0.user_id < $1.user_id : order == .orderedAscending
        }
        var result: [Self] = []
        var outside: [Self] = []
        for person in people {
            if memberIDs.contains(person.user_id) { result.append(.person(person, inConversation: true)) }
            else { outside.append(.person(person, inConversation: false)) }
        }
        if allowsGroups(in: channel, memberCount: memberIDs.count) { result += [.channel, .here] }
        return result + outside
    }

    /// Match in order against either name. The official picker prefers a
    /// shorter span, then a match beginning nearer the start of the name.
    static func matches(_ choices: [Self], query: String) -> [Self] {
        // The rows show "@name", so the sign can be typed too.
        let query = query.hasPrefix("@") ? String(query.dropFirst()) : query
        if query.isEmpty { return choices }
        let matcher = ChatSearchMatch(query: query.withoutAccents)
        let ranked = choices.compactMap { choice -> (choice: Self, score: Double, name: String)? in
            let names: [String]
            switch choice {
            case .person(let user, _): names = [user.username ?? "", user.nickname]
            case .channel, .here: names = [String(choice.id.dropFirst())]
            }
            guard let best = names.map({ matcher.score($0.withoutAccents) }).filter({ $0 != 0 }).max() else { return nil }
            return (choice, best, names[0])
        }
        return ranked.sorted {
            if $0.choice.outsideConversation != $1.choice.outsideConversation { return !$0.choice.outsideConversation }
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.choice.presence != $1.choice.presence { return $0.choice.presence > $1.choice.presence }
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.choice.id < $1.choice.id : order == .orderedAscending
        }.map(\.choice)
    }
}
