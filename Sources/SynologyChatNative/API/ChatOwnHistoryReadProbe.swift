#if DEBUG
import Foundation

/// Read-only check of paging, long absences, unread windows, saved messages and archive filters on the real server.
/// Reads message content only from Peter's own conversation 93 and archive 26. Prints counts, never content.
@MainActor enum ChatOwnHistoryReadProbe {
    private static let reads: Set<String> = ["SYNO.Chat.Post.list", "SYNO.Chat.Post.search", "SYNO.Chat.Channel.list", "SYNO.Chat.User.list",
                                             "SYNO.Chat.Channel.Member.get", "SYNO.Chat.Archive.list", "SYNO.Chat.Archive.list_name"]

    static func run() async -> Bool {
        let channel: Int64 = 93
        var stage = "remembered preview session", refused: [String] = []
        do {
            let api = try await ChatOwnReadProbe.rememberedPeterClient()
            api.debugRequestGuard = { request in
                var form = URLComponents()
                form.percentEncodedQuery = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                let fields = Dictionary((form.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
                let call = (fields["api"] ?? "") + "." + (fields["method"] ?? "")
                guard reads.contains(call) else { refused.append(call); throw ChatAPIError.unsupportedAPI }
            }
            stage = "own-account conversation membership"
            let (channels, _) = try await ChatOwnReadProbe.verifiedPeterPair(api)
            guard let conversation = channels.first(where: { $0.id == channel }) else { throw ChatAPIError.invalidResponse }

            stage = "whole history"
            var all = try ChatHistoryWindow.validated(try await api.posts(channelID: channel), channelID: channel), pages = 1
            while pages < 80, let first = all.first?.id {
                let page = try ChatHistoryWindow.validated(try await api.posts(channelID: channel, before: first), channelID: channel)
                let merged = ChatTimeline.merge(all, page)
                guard merged.count > all.count else { break }
                all = merged; pages += 1
            }
            let main = all.filter { !$0.isReply }
            print("Read \(main.count) messages in \(pages) pages. Last visit reported: \(conversation.last_view_at != nil).")
            guard main.count >= 40 else { throw ChatAPIError.invalidResponse }

            stage = "loading while scrolling"
            let model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false, notificationDefaults: nil)
            model.connected = true; model.channels = [conversation]; model.selection = channel
            model.loadSelection(returningToLatest: true)
            await model.historyTask?.value
            var steps = 0
            while model.canLoadHistoryWhileScrolling(newer: false), steps < 200 {
                let before = model.posts.count
                await model.loadHistoryWhileScrolling(newer: false, still: {})
                steps += 1
                if model.posts.count == before, model.canLoadOlder { break }
            }
            let loaded = model.posts.filter { ($0.delete_at ?? 0) == 0 }.map(\.id), start = loaded.first ?? 0
            let expected = main.filter { ($0.delete_at ?? 0) == 0 && $0.id >= start }.map(\.id)
            print("Scrolling loaded \(loaded.count) messages in \(steps) further pages. Same as reading them one page at a time: \(loaded == expected). Reached the beginning: \(!model.canLoadOlder).")
            guard loaded == expected, !model.canLoadOlder, model.error == nil else { throw ChatAPIError.invalidResponse }

            stage = "missed messages"
            let short = main[main.count - 35].id
            let bridge = try await api.mainHistoryRefresh(channelID: channel, anchorID: nil, context: false, cachedLatest: short)
            let bridged = Set(bridge.flatMap { $0.posts.map(\.id) })
            let missing = main.filter { $0.id >= short && !bridged.contains($0.id) }.count
            print("After 34 missed messages, \(missing) were left out.")
            guard missing == 0 else { throw ChatAPIError.invalidResponse }
            do {
                let windows = try await api.mainHistoryRefresh(channelID: channel, anchorID: nil, context: false, cachedLatest: main[0].id)
                print("The whole conversation was bridged without a gap: \(windows.contains { $0.latest }).")
            } catch let gap as ChatMainHistoryGap {
                let known = gap.windows.contains { $0.posts.contains { $0.id == main[0].id } }
                print("The whole conversation is too long to bridge. The known message was read again: \(known).")
                guard known else { throw ChatAPIError.invalidResponse }
            }
            let last = main[main.count - 1].id
            let none = try await api.hasPost(after: last, in: channel), some = try await api.hasPost(after: short, in: channel)
            guard !none, some else { throw ChatAPIError.invalidResponse }

            stage = "opening at the last visit"
            for index in [main.count / 2, main.count - 5] {
                let time = main[index].create_at
                let page = try await api.posts(channelID: channel, aroundViewTime: Int64(time))
                let seen = page.filter { $0.create_at <= time }, later = page.filter { $0.create_at > time }
                let nextID = main.first { $0.create_at > time }?.id
                print("Around a visit time: \(seen.count) before, \(later.count) after. The first later message is the right one: \(later.first?.id == nextID).")
                guard !seen.isEmpty, later.first?.id == nextID, seen.last?.id == main.last(where: { $0.create_at <= time })?.id else { throw ChatAPIError.invalidResponse }
            }

            stage = "saved messages"
            var filters = ChatSearchFilters(); filters.attribute = .star
            let saved = try await api.searchMessages(query: "", channelID: nil, filters: filters).search_results
            let times = saved.map { $0.star_at ?? 0 }, created = saved.map(\.create_at)
            print("Saved messages on the first page: \(saved.count). With a saved time: \(times.filter { $0 > 0 }.count). Server order by saved time: \(times == times.sorted(by: >)), by message time: \(created == created.sorted(by: >)).")

            stage = "archive search filters"
            guard try await api.members(channelID: 97) == [10],
                  let archive = try await api.archives(kind: .private, name: "Peter-Native-Archive-test").first(where: { $0.id == 26 }) else { throw ChatAPIError.invalidResponse }
            var own = ChatSearchFilters(); own.authorIDs = [10]
            var other = ChatSearchFilters(); other.authorIDs = [6]
            let mine = try await api.searchArchives(scopes: [archive], query: "", collection: .files, filters: own).matches
            let theirs = try await api.searchArchives(scopes: [archive], query: "", collection: .files, filters: other).matches
            print("Archive files from this account: \(mine.count), from the other account: \(theirs.count).")
            guard mine.count >= 2, mine.allSatisfy({ $0.post.creator_id == 10 }), theirs.allSatisfy({ $0.post.creator_id == 6 }) else { throw ChatAPIError.invalidResponse }

            print("Requests refused by the read-only guard: \(refused.count).")
            return refused.isEmpty
        } catch {
            print("History check stopped at \(stage): \(type(of: error)). Refused requests: \(Set(refused).sorted()).")
            return false
        }
    }
}
#endif
