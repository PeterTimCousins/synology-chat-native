import Foundation

/// A read-only projection of the server's reaction membership. Unknown emoji
/// identifiers remain visible; unavailable people retain their stable user ID.
struct ChatReactionDetails: Equatable {
    struct Group: Identifiable, Equatable {
        let id: String
        var userIDs: [Int64]
    }
    struct Person: Identifiable, Equatable {
        let id: Int64
        let reactionNames: [String]
    }
    let groups: [Group]
    init(_ reactions: [ChatReaction]) {
        var ordered: [Group] = []
        var indices: [String:Int] = [:]
        var seenUsers: [Set<Int64>] = []
        for reaction in reactions where !reaction.sticker_name.isEmpty {
            let name = reaction.sticker_name
            let index = indices[name] ?? ordered.count
            if index == ordered.count {
                indices[name] = index
                ordered.append(.init(id:name,userIDs:[]))
                seenUsers.append([])
            }
            for id in reaction.user_ids where id > 0 && seenUsers[index].insert(id).inserted {
                ordered[index].userIDs.append(id)
            }
        }
        groups = ordered.filter { !$0.userIDs.isEmpty }
    }
    var reactionCount: Int { groups.reduce(0) { $0 + $1.userIDs.count } }
    func people(reaction: String? = nil) -> [Person] {
        var ids: [Int64] = []
        var namesByPerson: [Int64:[String]] = [:]
        for group in groups where reaction == nil || group.id == reaction {
            for id in group.userIDs {
                if namesByPerson[id] == nil { ids.append(id) }
                namesByPerson[id,default:[]].append(group.id)
            }
        }
        return ids.map { Person(id:$0,reactionNames:namesByPerson[$0] ?? []) }
    }
}
