import Foundation

/// An authoritative raw read, not a model mutation. A complete recent window
/// has reached a short history page; bounded anchor windows are never complete.
struct ChatMainHistoryRefreshWindow {
    let posts:[ChatPost]
    let latest:Bool
    let complete:Bool
}

/// More was missed than a refresh reads back. The window touches the last message that was known,
/// and nothing newer than that window may be joined to it.
struct ChatMainHistoryGap: Error {
    let windows: [ChatMainHistoryRefreshWindow]
}

extension ChatAPIClient {
    func mainHistoryRefresh(channelID:Int64,anchorID:Int64?,context:Bool,cachedLatest:Int64?,
                            onScreen:@MainActor () -> Int64? = { nil }) async throws -> [ChatMainHistoryRefreshWindow] {
        guard channelID > 0,anchorID == nil || anchorID! > 0,cachedLatest == nil || cachedLatest! > 0 else { throw ChatAPIError.invalidResponse }
        var windows:[ChatMainHistoryRefreshWindow] = []
        if let anchorID {
            let posts = try await mainRefreshPage(channelID:channelID,anchor:anchorID,previous:15,next:15,maximum:31)
            windows.append(.init(posts:posts,latest:false,complete:false))
        }
        if !context || anchorID == nil {
            var recent = try await mainRefreshPage(channelID:channelID,anchor:nil,previous:30,next:0,maximum:30)
            var complete = recent.count < 30,bridgeReads = 0
            while !complete,let cachedLatest,let oldest = recent.first?.id,oldest > cachedLatest {
                guard bridgeReads < 10 else {
                    // A reader in newer live messages is on the far side of the gap, and one at the bottom has no
                    // window. The last known messages are read instead, because they may have changed as well.
                    let touchesKnown = anchorID.map { $0 <= cachedLatest } == true || windows.contains { $0.posts.first.map { $0.id <= cachedLatest } == true }
                    if !touchesKnown {
                        do {
                            let known = try await mainRefreshPage(channelID:channelID,anchor:cachedLatest,previous:30,next:1,maximum:32)
                            windows = [.init(posts:known,latest:false,complete:false)]
                        } catch where ChatAPIError.meansMissingPost(error) { } // The known rows stay as they are.
                    }
                    throw ChatMainHistoryGap(windows: windows)
                }
                let page: [ChatPost]
                do { page = try await mainRefreshPage(channelID:channelID,anchor:oldest,previous:30,next:0,maximum:31) }
                // This one was deleted just now. Only the reader's own place may be reported as missing.
                catch where ChatAPIError.meansMissingPost(error) { throw ChatAPIError.invalidResponse }
                complete = page.count < 30
                let earlier = ChatHistoryWindow.count(page,before:oldest)
                guard complete || earlier > 0 else { throw ChatAPIError.invalidResponse }
                let merged = ChatTimeline.merge(recent,page)
                guard complete || merged.first.map({ $0.id < oldest }) == true else { throw ChatAPIError.invalidResponse }
                recent = merged;bridgeReads += 1
            }
            // Somebody reading further up has loaded rows between that place and the newest page. They may have changed
            // as well, so a few more pages check them. Without an answer the known rows stay.
            // The same goes for rows on screen above the newest page, in a tall window.
            var readerEnd = windows.first?.posts.last?.id
            if readerEnd == nil { readerEnd = await onScreen() }
            while !context,!complete,bridgeReads < 5,let readerEnd,let oldest = recent.first?.id,oldest > readerEnd,
                  let page = try? await mainRefreshPage(channelID:channelID,anchor:oldest,previous:30,next:0,maximum:31) {
                complete = page.count < 30 && page.contains { $0.id == oldest }
                guard complete || ChatHistoryWindow.count(page,before:oldest) > 0 else { break }
                recent = ChatTimeline.merge(recent,page);bridgeReads += 1
            }
            try Task.checkCancellation()
            // Aggregate the bridge before exposing any authoritative recent
            // result. A bad page returns no partial refresh, and a gap says so.
            windows.append(.init(posts:recent,latest:true,complete:complete))
        }
        return windows
    }
    func hasPost(after boundary: Int64, in channelID: Int64) async throws -> Bool {
        let page = try await mainRefreshPage(channelID: channelID, anchor: boundary, previous: 0, next: 1, maximum: 2)
        return page.contains { $0.id > boundary }
    }

    private func mainRefreshPage(channelID:Int64,anchor:Int64?,previous:Int,next:Int,maximum:Int) async throws -> [ChatPost] {
        var parameters:[String:ChatParameter] = ["channel_id":.integer(channelID),"prev_count":.integer(Int64(previous)),"next_count":.integer(Int64(next))]
        if let anchor { parameters["post_id"] = .integer(anchor) }
        try Task.checkCancellation()
        let page:PostList = try await perform(requestForCall(api:"SYNO.Chat.Post",method:"list",version:5,parameters:parameters))
        try Task.checkCancellation()
        guard page.posts.count <= maximum,Set(page.posts.map(\.id)).count == page.posts.count else { throw ChatAPIError.invalidResponse }
        let posts = try ChatHistoryWindow.validated(page.posts,channelID:channelID)
        if let anchor {
            guard ChatHistoryWindow.count(posts,before:anchor) <= previous,posts.filter({ $0.id > anchor }).count <= next else { throw ChatAPIError.invalidResponse }
        }
        return posts
    }
}
