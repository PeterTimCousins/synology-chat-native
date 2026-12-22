import Foundation

/// Reads that need one request per conversation: a few at a time, never one after another.
@MainActor enum NativeMemberReads {
    static let limit = 4

    /// Runs `work` for each ID in order, at most `limit` at once. When `work` returns false no further one starts.
    static func forEach(_ ids: [Int64], work: @escaping @MainActor (Int64) async -> Bool) async {
        await withTaskGroup(of: Bool.self) { group in
            var waiting = ids[...]
            for id in waiting.prefix(limit) { group.addTask { await work(id) } }
            waiting = waiting.dropFirst(limit)
            while let goesOn = await group.next() {
                if !goesOn || Task.isCancelled { waiting = [] }
                if let id = waiting.popFirst() { group.addTask { await work(id) } }
            }
        }
    }

    /// Every conversation's members, or the first error. With `tolerant`, an unreadable conversation is
    /// only left out, and a lost connection keeps what was read as an incomplete result. A lost sign-in still fails.
    static func all(_ ids: [Int64], tolerant: Bool, read: @escaping @MainActor (Int64) async throws -> [Int64]) async throws -> (members: [Int64: [Int64]], complete: Bool) {
        var result: [Int64: [Int64]] = [:], failure: Error?, complete = true
        await forEach(ids) { id in
            do {
                let members = try await read(id)
                guard Set(members).count == members.count, members.allSatisfy({ $0 > 0 }) else { throw ChatAPIError.invalidResponse }
                result[id] = members
                return true
            } catch {
                if tolerant, NativeConversationBootstrap.canDeferMemberFailure(error) { return true }
                if tolerant, case ChatAPIError.connection = error { complete = false; return false }
                if failure == nil { failure = error }
                return false
            }
        }
        if let failure { throw failure }
        try Task.checkCancellation()
        return (result, complete)
    }
}

/// The conversations whose members must come straight from the server before the switcher's
/// data may be acted on. Everything else uses the members that are already known.
struct NativeConversationCheck {
    var channelIDs: Set<Int64> = []
    /// Any conversation that has, or may have, exactly these people.
    var people: Set<Set<Int64>> = []
    /// Leaves an unreadable conversation out instead of failing.
    var tolerant = false

    func includes(_ channel: ChatChannel, known: Set<Int64>?) -> Bool {
        if channelIDs.contains(channel.id) { return true }
        guard channel.type == "anonymous" else { return false }
        return people.contains { wanted in known.map { $0 == wanted } ?? (channel.total_member_count.map { $0 == wanted.count } ?? true) }
    }
}
