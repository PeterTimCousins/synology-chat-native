import XCTest
@testable import SynologyChatNative

@MainActor final class ChatThreadCollectionTests: XCTestCase {
    private func post(_ id:Int,channel:Int = 93,time:Int = 1000,thread:Int = 0,count:Int? = 1) throws -> ChatPost {
        var fields: [String: Any] = ["post_id": id, "channel_id": channel, "creator_id": 10, "message": "Synthetic thread",
                                     "type": "normal", "create_at": time, "thread_id": thread]
        fields["comment_count"] = count
        return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
    }
    private func api() async throws -> ChatAPIClient {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [ThreadCollectionStub.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://synthetic.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:config))
        try await api.discover();return api
    }
    private func channel(subscriptions:[Int]) throws -> ChatChannel {
        try JSONDecoder().decode(ChatChannel.self,from:JSONSerialization.data(withJSONObject:["channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0,"subscribes":subscriptions]))
    }
    private func model(subscriptions:[Int] = [1]) async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(client:try await api(),restoreNotificationPreference:false)
        model.channels = [try channel(subscriptions:subscriptions)];model.selection = 93;model.connected = true;model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    override func tearDown() { ThreadCollectionStub.handler = nil;ThreadCollectionStub.holdWrites = false;ThreadCollectionStub.holdChannelReads = false;ThreadCollectionStub.holdMemberReads = false;ThreadCollectionStub.held = nil;super.tearDown() }
    func testAggregateOrdersByLatestActivityAndRejectsUnrelatedReplies() async throws {
        let store = NativeThreadsStore()
        store.load(channelIDs:[93,94]) { id,offset in
            XCTAssertEqual(offset,0)
            if id == 93 {
                return ChatThreadCollectionPage(search_results:[try self.post(1)],related_posts:[try self.post(11,time:4000,thread:1),try self.post(999,channel:94,time:9000,thread:1),try self.post(998,time:8000,thread:2)],total:1)
            }
            return ChatThreadCollectionPage(search_results:[try self.post(2,channel:94,time:2000)],related_posts:[try self.post(21,channel:94,time:3000,thread:2)],total:1)
        }
        await store.task?.value
        XCTAssertEqual(store.entries.map(\.id),[1,2]);XCTAssertEqual(store.entries.map { $0.latest?.id },[11,21]);XCTAssertFalse(store.hasMore)
    }
    func testTheNextPageFollowsTheListOnlyForTheConversationListedLast() async throws {
        let store = NativeThreadsStore()
        func load(_ totals: [Int64:Int], _ request: NativeThreadsStore.Request = .refresh) async {
            store.load(channelIDs: [93,94], request: request) { id, offset in
                if totals[id] == nil { throw ChatAPIError.connection }
                // Conversation 93 is the busy one, so its threads come first.
                return ChatThreadCollectionPage(search_results: [try self.post(Int(id) * 10 + offset, channel: Int(id), time: (id == 93 ? 5000 : 1000) - offset)], related_posts: [], total: totals[id]!)
            }
            await store.task?.value
        }
        await load([93:2,94:1]); XCTAssertTrue(store.hasMore); XCTAssertFalse(store.nextPageFollowsTheList)
        await load([93:2,94:2]); XCTAssertFalse(store.nextPageFollowsTheList)
        await load([93:1,94:2]); XCTAssertTrue(store.nextPageFollowsTheList)
        await load([93:1,94:2], .more); XCTAssertFalse(store.hasMore); XCTAssertFalse(store.nextPageFollowsTheList)
        store.clear(); XCTAssertFalse(store.nextPageFollowsTheList)
    }
    func testReplyTotalsRequireAConsistentServerCount() throws {
        let first = try post(11, thread: 1), second = try post(12, thread: 1)
        func entry(_ count: Int?, _ related: [ChatPost], deleted: Set<Int64> = []) throws -> NativeThreadEntry {
            NativeThreadEntry(root: try post(1, count: count), related: related, deleted: deleted)
        }
        XCTAssertNil(try entry(nil, []).replyCount)
        XCTAssertNil(try entry(nil, [first]).replyCount)
        XCTAssertNil(try entry(-1, []).replyCount)
        XCTAssertEqual(try entry(0, []).replyCount, 0)
        XCTAssertNil(try entry(0, [first]).replyCount)
        XCTAssertEqual(try entry(1, [first, first]).replyCount, 1)
        XCTAssertNil(try entry(1, [first, second]).replyCount)
        XCTAssertEqual(try entry(8, [second]).replyCount, 8)
        let stale = try entry(8, [first, second], deleted: [12])
        XCTAssertNil(stale.replyCount)
        XCTAssertEqual(stale.latest?.id, 11)
    }

    func testIndependentOffsetsOverlapAndPartialFailureRecoverWithoutLosingOtherThreads() async throws {
        let store = NativeThreadsStore();var requests:[String] = []
        store.load(channelIDs:[93,94]) { id,offset in
            requests.append("\(id):\(offset)")
            if id == 94 { throw ChatAPIError.connection }
            return ChatThreadCollectionPage(search_results:try (1...25).map { try self.post($0) },related_posts:[],total:27)
        }
        await store.task?.value
        XCTAssertEqual(store.entries.count,25);XCTAssertEqual(store.failures.count,1);XCTAssertTrue(store.hasMore)
        store.load(channelIDs: [93,94], request: .more) { id, offset in
            requests.append("\(id):\(offset)")
            return ChatThreadCollectionPage(search_results:[try self.post(25),try self.post(26)],related_posts:[],total:27)
        }
        await store.task?.value
        XCTAssertEqual(requests,["93:0","94:0","93:25"])
        XCTAssertFalse(store.hasMore); XCTAssertNotNil(store.failures[94])
        store.load(channelIDs: [93,94], request: .retry) { id, offset in
            requests.append("\(id):\(offset)")
            return ChatThreadCollectionPage(search_results:[try self.post(100,channel:94),try self.post(101,channel:94)],related_posts:[],total:2)
        }
        await store.task?.value
        XCTAssertEqual(requests,["93:0","94:0","93:25","94:0"])
        XCTAssertEqual(store.entries.count,28);XCTAssertTrue(store.failures.isEmpty);XCTAssertFalse(store.hasMore)
    }

    func testRefreshRetainsLoadedDepthAndPublishesAWholeConversationWhenRetrySucceeds() async throws {
        let store = NativeThreadsStore()
        var changed = false, interrupt = false, requests: [Int] = []
        let load: NativeThreadsStore.Loader = { _, offset in
            requests.append(offset)
            if offset == 2 && interrupt { throw URLError(.networkConnectionLost) }
            let ids = offset == 0 ? (changed ? [1,4] : [1,2]) : (changed ? [5] : [3])
            return ChatThreadCollectionPage(search_results: try ids.map { try self.post($0) }, related_posts: [
                try self.post(changed ? 12 : 10, thread:1)
            ], total:3)
        }
        store.load(channelIDs:[93],using:load);await store.task?.value
        store.load(channelIDs:[93],request:.more,using:load);await store.task?.value
        changed = true; interrupt = true
        store.load(channelIDs:[93],using:load);await store.task?.value
        XCTAssertEqual(requests,[0,2,0,2])
        XCTAssertEqual(Set(store.entries.map(\.id)),[1,2,3])
        XCTAssertEqual(store.entries.first { $0.id == 1 }?.latest?.id,10)
        XCTAssertNotNil(store.failures[93]);XCTAssertFalse(store.hasMore)
        interrupt = false
        store.load(channelIDs:[93],request:.retry,using:load);await store.task?.value
        XCTAssertEqual(requests,[0,2,0,2,0,2])
        XCTAssertEqual(Set(store.entries.map(\.id)),[1,4,5])
        XCTAssertEqual(store.entries.first { $0.id == 1 }?.latest?.id,12)
        XCTAssertTrue(store.failures.isEmpty);XCTAssertFalse(store.hasMore)
    }

    func testRetryOfFailedLaterPageResumesItsOwnOffsetWithoutReadingHealthyConversation() async throws {
        let store = NativeThreadsStore()
        var requests: [String] = []
        var interrupt = true
        let load: NativeThreadsStore.Loader = { id, offset in
            requests.append("\(id):\(offset)")
            if id == 93 && offset == 1 && interrupt { throw ChatAPIError.connection }
            let root = try self.post(Int(id) * 10 + offset, channel: Int(id))
            return ChatThreadCollectionPage(search_results: [root], related_posts: [], total: id == 93 ? 3 : 2)
        }
        store.load(channelIDs: [93,94], using: load); await store.task?.value
        store.load(channelIDs: [93,94], request: .more, using: load); await store.task?.value
        XCTAssertFalse(store.hasMore)
        XCTAssertEqual(Set(store.entries.map(\.id)), [930,940,941])
        interrupt = false
        store.load(channelIDs: [93,94], request: .retry, using: load); await store.task?.value
        XCTAssertEqual(requests, ["93:0","94:0","93:1","94:1","93:1"])
        XCTAssertTrue(store.hasMore)
        store.load(channelIDs: [93,94], request: .more, using: load); await store.task?.value
        XCTAssertEqual(requests.last, "93:2"); XCTAssertFalse(store.hasMore)
        XCTAssertEqual(Set(store.entries.map(\.id)), [930,931,932,940,941])
    }

    func testLiveChangesReadOnlyTheFollowedConversationAndCombinePendingSignals() async throws {
        let store = NativeThreadsStore()
        var requests: [Int64] = []
        var reply = 11
        let load: NativeThreadsStore.Loader = { channel, offset in
            requests.append(channel)
            XCTAssertEqual(offset, 0)
            if channel == 94 {
                return ChatThreadCollectionPage(search_results: [try self.post(2, channel: 94, time: 3000)], related_posts: [], total: 1)
            }
            return ChatThreadCollectionPage(search_results: [try self.post(1)], related_posts: [
                try self.post(reply, time: reply == 11 ? 1000 : 5000, thread: 1)
            ], total: 1)
        }
        store.load(channelIDs: [93,94], using: load)
        await store.task?.value
        XCTAssertEqual(store.entries.map(\.id), [2,1])
        store.receive(.init(channelID: 93, postID: 91, threadID: 90, deleted: false), subscriptions: [1], using: load)
        XCTAssertNil(store.task)
        reply = 12
        for postID: Int64 in [1,12] {
            store.receive(.init(channelID: 93, postID: postID, threadID: 1, deleted: false), subscriptions: [1], using: load)
        }
        await store.task?.value
        XCTAssertEqual(requests, [93,94,93])
        XCTAssertEqual(store.entries.map(\.id), [1,2])
        XCTAssertEqual(store.entries.first?.latest?.id, 12)
    }

    func testDeletedPreviewStaysHiddenAcrossFailedRefreshAndStaleServerEcho() async throws {
        let store = NativeThreadsStore()
        var interrupted = false
        let load: NativeThreadsStore.Loader = { _, offset in
            XCTAssertEqual(offset, 0)
            if interrupted { throw ChatAPIError.connection }
            return ChatThreadCollectionPage(search_results: [try self.post(1), try self.post(2)], related_posts: [
                try self.post(10, thread: 1), try self.post(11, thread: 1)
            ], total: 2)
        }
        store.load(channelIDs: [93], using: load)
        await store.task?.value
        XCTAssertEqual(store.entries.first { $0.id == 1 }?.latest?.id, 11)
        interrupted = true
        store.receive(.init(channelID: 93, postID: 11, threadID: 0, deleted: true), subscriptions: [1,2], using: load)
        XCTAssertNil(store.entries.first { $0.id == 1 }?.latest)
        XCTAssertNil(store.entries.first { $0.id == 1 }?.replyCount)
        await store.task?.value
        XCTAssertNotNil(store.failures[93])
        XCTAssertEqual(Set(store.entries.map(\.id)), [1,2])
        interrupted = false
        store.load(channelIDs: [93], request: .retry, using: load)
        await store.task?.value
        XCTAssertEqual(store.entries.first { $0.id == 1 }?.latest?.id, 10)
        store.receive(.init(channelID: 93, postID: 1, threadID: nil, deleted: true), subscriptions: [1,2], using: load)
        XCTAssertEqual(store.entries.map(\.id), [2])
        await store.task?.value
        XCTAssertEqual(store.entries.map(\.id), [2])
        XCTAssertTrue(store.failures.isEmpty)
    }

    func testReopenedCollectionOmitsKnownDeletionsAndAdvancesByRawPageSize() async throws {
        let store = NativeThreadsStore()
        var offsets: [Int] = []
        let load: NativeThreadsStore.Loader = { _, offset in
            offsets.append(offset)
            let ids = offset == 0 ? [1,2] : [3]
            return ChatThreadCollectionPage(search_results: try ids.map { try self.post($0) },
                                           related_posts: [try self.post(21, thread: 2)], total: 3)
        }
        store.load(channelIDs: [93], knownDeletedPosts: [1,21], using: load)
        await store.task?.value
        XCTAssertEqual(store.entries.map(\.id), [2])
        XCTAssertNil(store.entries.first?.latest)
        XCTAssertTrue(store.hasMore)
        store.load(channelIDs: [93], request: .more, using: load)
        await store.task?.value
        XCTAssertEqual(offsets, [0,2])
        XCTAssertEqual(Set(store.entries.map(\.id)), [2,3])
        XCTAssertFalse(store.hasMore)
    }

    func testLiveChangeSupersedesAppendAndRetainsRequestedDepthThroughRetry() async throws {
        let store = NativeThreadsStore()
        var requests: [Int] = []
        var pending: CheckedContinuation<ChatThreadCollectionPage, Error>?
        var failReplacement = true
        let load: NativeThreadsStore.Loader = { _, offset in
            requests.append(offset)
            if requests == [0,1] {
                return try await withCheckedThrowingContinuation { pending = $0 }
            }
            if offset == 1 && failReplacement { throw ChatAPIError.connection }
            let root = offset == 0 ? 1 : 3
            return ChatThreadCollectionPage(search_results: [try self.post(root)], related_posts: [], total: 3)
        }
        store.load(channelIDs: [93], using: load)
        await store.task?.value
        store.load(channelIDs: [93], request: .more, using: load)
        while pending == nil { await Task.yield() }
        store.receive(.init(channelID: 93, postID: 1, threadID: 1, deleted: true), subscriptions: [1,2,3], using: load)
        store.receive(.init(channelID: 93, postID: 31, threadID: 3, deleted: false), subscriptions: [1,2,3], using: load)
        pending?.resume(returning: ChatThreadCollectionPage(search_results: [try post(2)], related_posts: [], total: 3))
        await store.task?.value
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertNotNil(store.failures[93])
        failReplacement = false
        store.load(channelIDs: [93], request: .retry, using: load)
        await store.task?.value
        XCTAssertEqual(requests, [0,1,0,1,0,1])
        XCTAssertEqual(store.entries.map(\.id), [3])
        XCTAssertTrue(store.hasMore)
        XCTAssertTrue(store.failures.isEmpty)
    }

    func testDeniedRefreshRemovesOnlyDeniedCardsAndNarrowerScopeRetiresOldReads() async throws {
        let store = NativeThreadsStore()
        let load: NativeThreadsStore.Loader = { id,_ in
            ChatThreadCollectionPage(search_results:[try self.post(Int(id),channel:Int(id))],related_posts:[],total:1)
        }
        store.load(channelIDs:[93,94],using:load);await store.task?.value
        store.load(channelIDs:[93,94]) { id, offset in
            if id == 94 { throw ChatAPIError.http(403) }
            return try await load(id,offset)
        }
        await store.task?.value
        XCTAssertEqual(store.entries.map(\.id),[93]);XCTAssertNotNil(store.failures[94])
        var pending: CheckedContinuation<ChatThreadCollectionPage,Error>?
        store.load(channelIDs:[93,94],request:.retry) { _,_ in try await withCheckedThrowingContinuation { pending = $0 } }
        let old = store.task
        while pending == nil { await Task.yield() }
        store.load(channelIDs:[93],using:load);await store.task?.value
        pending?.resume(returning:try await load(94,0));await old?.value
        XCTAssertEqual(store.entries.map(\.id),[93]);XCTAssertTrue(store.failures.isEmpty)
    }
    func testChangingScopeDiscardsLateUncancellableOldResponse() async throws {
        let store = NativeThreadsStore();var pending:CheckedContinuation<ChatThreadCollectionPage,Error>?
        store.load(channelIDs:[93]) { _,_ in try await withCheckedThrowingContinuation { pending = $0 } }
        let old = store.task
        while pending == nil { await Task.yield() }
        store.load(channelIDs:[94]) { _,_ in ChatThreadCollectionPage(search_results:[try self.post(2,channel:94)],related_posts:[],total:1) }
        await store.task?.value
        pending?.resume(returning:ChatThreadCollectionPage(search_results:[try post(1)],related_posts:[],total:1));await old?.value
        XCTAssertEqual(store.entries.map(\.id),[2]);XCTAssertFalse(store.loading)
        store.clear();XCTAssertTrue(store.entries.isEmpty)
    }
    func testRefreshingThreadsDiscoversFollowedConversationMissingFromCachedSubscriptions() async throws {
        let model = try await model(subscriptions: [])
        let root = try post(1)
        model.draft = "Unsent in the original conversation"
        XCTAssertEqual(model.followsThread(root), false)
        var reads = 0
        let membership = expectation(description: "Direct peer identity requested")
        ThreadCollectionStub.handler = { fields in
            if fields["api"] == "SYNO.Chat.Channel.Member" {
                XCTAssertEqual(fields["method"], "get")
                membership.fulfill()
                return Data(#"{"success":true,"data":{"user_ids":[6,10]}}"#.utf8)
            }
            XCTAssertEqual(fields["api"], "SYNO.Chat.Channel")
            XCTAssertEqual(fields["method"], "list")
            reads += 1
            return Data(#"{"success":true,"data":{"channels":[{"channel_id":93,"name":"Peter","type":"anonymous","unread":0,"encrypted":false,"subscribes":[1]}]}}"#.utf8)
        }
        await model.refreshThreadCollectionChannels()
        await fulfillment(of: [membership], timeout: 2)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.followsThread(root), true)
        XCTAssertEqual(model.selection, 93)
        XCTAssertEqual(model.draft, "Unsent in the original conversation")
    }

    func testOpenThreadWithoutReplyPreviewReadsLatestRepliesAndKeepsOrdinaryRootLinksInMainContext() async throws {
        let model = try await model()
        let root = try post(1)
        var threadReads = 0
        ThreadCollectionStub.handler = { fields in
            XCTAssertEqual(fields["method"], "list")
            if fields["thread_id"] == "1" {
                threadReads += 1
                XCTAssertNil(fields["post_id"])
                return Data(#"{"success":true,"data":{"posts":[{"post_id":2,"thread_id":1,"channel_id":93,"creator_id":10,"type":"normal","message":"Newest","create_at":2000}]}}"#.utf8)
            }
            XCTAssertEqual(fields["post_id"], "1")
            return Data(#"{"success":true,"data":{"posts":[{"post_id":1,"channel_id":93,"creator_id":10,"type":"normal","message":"Canonical root","create_at":1000}]}}"#.utf8)
        }
        XCTAssertTrue(model.navigateToThread(root, replyID: nil))
        await model.historyTask?.value
        XCTAssertEqual(model.threadRoot?.message, "Canonical root")
        XCTAssertEqual(model.replies.map(\.id), [2])
        XCTAssertFalse(model.threadViewingContext)
        model.closeThread()
        XCTAssertTrue(model.navigateToMessage(channelID:93, postID:1, threadID:1))
        await model.historyTask?.value
        XCTAssertNil(model.threadRoot); XCTAssertEqual(model.scrollPostID, 1)
        XCTAssertEqual(threadReads, 1)
    }

    func testAPIUsesDocumentedThreadPageAndSubscriptionParameters() async throws {
        var methods:[String] = []
        ThreadCollectionStub.handler = { fields in
            methods.append(fields["method"]!)
            if fields["method"] == "thread_list" {
                XCTAssertEqual(fields["channel_id"],"93");XCTAssertEqual(fields["offset"],"25");XCTAssertEqual(fields["limit"],"25");XCTAssertEqual(fields["related_comment_count"],"1");XCTAssertEqual(fields["version"],"5")
                return Data(#"{"success":true,"data":{"search_results":[],"related_posts":[],"total":0}}"#.utf8)
            }
            XCTAssertEqual(fields["version"],"1");XCTAssertEqual(fields["post_id"],"123");XCTAssertNil(fields["channel_id"])
            return Data(#"{"success":true}"#.utf8)
        }
        let api = try await api();_ = try await api.threadCollection(channelID:93,offset:25)
        try await api.setThreadSubscription(postID:123,enabled:true);try await api.setThreadSubscription(postID:123,enabled:false)
        do { _ = try await api.threadCollection(channelID:0);XCTFail("Invalid scope") } catch ChatAPIError.invalidResponse { }
        XCTAssertEqual(methods,["thread_list","create","delete"])
    }
    func testSubscriptionUsesCanonicalChannelStateAndRejectsRepliesOrUnconfirmedChange() async throws {
        var follows = true;var confirm = true;var writes = 0
        ThreadCollectionStub.handler = { fields in
            if fields["api"] == "SYNO.Chat.Channel" {
                return try JSONSerialization.data(withJSONObject:["success":true,"data":["channels":[["channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0,"subscribes":follows ? [1] : []]]]])
            }
            writes += 1
            if confirm { follows = fields["method"] == "create" }
            return Data(#"{"success":true}"#.utf8)
        }
        let model = try await model();let root = try post(1);model.posts = [root]
        let stopped = await model.setThreadSubscription(root,enabled:false);XCTAssertTrue(stopped);XCTAssertEqual(model.followsThread(root),false)
        let restored = await model.setThreadSubscription(root,enabled:true);XCTAssertTrue(restored);XCTAssertEqual(model.followsThread(root),true)
        let reply = try post(2,thread:1)
        let rejected = await model.setThreadSubscription(reply,enabled:false);XCTAssertFalse(rejected);XCTAssertEqual(writes,2)
        confirm = false
        let mismatch = await model.setThreadSubscription(root,enabled:false);XCTAssertFalse(mismatch);XCTAssertEqual(model.followsThread(root),true)
        XCTAssertNotNil(model.error);XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }
    func testCollectionUnfollowTracksBotAvailabilityWhileKeepingItsReadableThread() async throws {
        let model = try await model()
        let root = try post(1)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":93,"name":"Bot","type":"chatbot","creator_id":7,"encrypted":false,"unread":0,"subscribes":[1]}"#.utf8))]
        for (disabled, hasURL, allowed) in [(false, false, false), (false, true, true), (true, true, false)] {
            let peer = try JSONSerialization.data(withJSONObject: ["user_id": 7, "nickname": "Thread bot", "type": "bot", "is_disabled": disabled, "has_url": hasURL])
            model.directory = [try JSONDecoder().decode(ChatUser.self, from: peer)]
            XCTAssertEqual(model.collectionAllowsUnfollow(root), allowed)
            XCTAssertTrue(model.canRead(root.channel_id))
            XCTAssertEqual(model.followsThread(root), true)
        }
    }

    func testNamedDirectCollectionPageCanDisplayWhilePeerMembershipLoadsOnce() async throws {
        let started = expectation(description: "Member lookup started")
        var reads = 0
        ThreadCollectionStub.holdMemberReads = true
        ThreadCollectionStub.handler = { fields in
            if fields["api"] == "SYNO.Chat.Channel.Member" {
                reads += 1
                started.fulfill()
                return Data()
            }
            return Data(#"{"success":true,"data":{"search_results":[{"post_id":1,"channel_id":93,"creator_id":10,"message":"Root","type":"normal","create_at":10}],"related_posts":[],"total":1}}"#.utf8)
        }
        let model = try await model()
        model.directory = [try JSONDecoder().decode(ChatUser.self, from: Data(#"{"user_id":6,"nickname":"Peer"}"#.utf8))]
        let page = try await model.threadCollection(channelID: 93, offset: 0)
        let root = try XCTUnwrap(page.search_results.first)
        XCTAssertFalse(model.collectionAllowsUnfollow(root))
        await fulfillment(of: [started], timeout: 2)
        _ = try await model.threadCollection(channelID: 93, offset: 0)
        ThreadCollectionStub.held?.finish(Data(#"{"success":true,"data":{"user_ids":[6,10]}}"#.utf8))
        for _ in 0..<100 where model.channelMemberIDs[93] == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.channelMemberIDs[93], [6, 10])
        XCTAssertTrue(model.collectionAllowsUnfollow(root))
        XCTAssertEqual(reads, 1)
    }

    func testLostSubscriptionAcknowledgementConfirmsOnlyTargetThreadWithoutResubmission() async throws {
        var methods: [String] = []
        var subscribed = false
        ThreadCollectionStub.handler = { fields in
            let method = try XCTUnwrap(fields["method"])
            methods.append(method)
            if fields["api"] == "SYNO.Chat.Post.Subscribe" {
                subscribed = method == "create"
                throw URLError(.networkConnectionLost)
            }
            return try JSONSerialization.data(withJSONObject: ["success": true, "data": ["channels": [
                ["channel_id": 93, "name": "Old sidebar name", "type": "anonymous", "encrypted": false,
                 "unread": 0, "unread_thread": subscribed ? ["1": 2] : [:], "subscribes": subscribed ? [1] : []]
            ]]])
        }
        let model = try await model(subscriptions: [42])
        model.channels[0].unread = 7
        let root = try post(1)
        for enabled in [true, false] {
            let confirmed = await model.setThreadSubscription(root, enabled: enabled)
            XCTAssertTrue(confirmed)
            XCTAssertEqual(model.followsThread(root), enabled)
            XCTAssertEqual(model.channels[0].unread_thread?["1"], enabled ? 2 : nil)
            XCTAssertEqual(model.channels[0].name, "Peter")
            XCTAssertEqual(model.channels[0].unread, 7)
            XCTAssertTrue(model.channels[0].subscribes?.contains(42) == true)
            XCTAssertNil(model.error)
        }
        XCTAssertEqual(methods, ["create", "list", "delete", "list"])
    }

    private func channelList(_ unread: [Int: [String: Int]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["success": true, "data": ["channels": unread.keys.sorted().map { id in
            ["channel_id": id, "name": "Channel \(id)", "type": "public", "encrypted": false, "unread": 0, "unread_thread": unread[id]!, "subscribes": [1, 2]] as [String: Any]
        }]])
    }
    func testMarkAllAsReadSendsOneRequestPerUnreadConversationAndUsesServerCounts() async throws {
        var writes: [[String: String]] = [], server: [Int: [String: Int]] = [93: ["1": 2, "2": 1], 94: [:], 95: ["7": 3]]
        ThreadCollectionStub.handler = { fields in
            guard fields["api"] == "SYNO.Chat.Post.Subscribe" else { return try self.channelList(server) }
            writes.append(fields)
            let id = try XCTUnwrap(fields["channel_id"].flatMap(Int.init)); server[id] = [:]
            if id == 95 { throw URLError(.networkConnectionLost) }
            return Data(#"{"success":true}"#.utf8)
        }
        let model = try await model()
        struct List: Decodable { struct Body: Decodable { let channels: [ChatChannel] }; let data: Body }
        model.channels = try JSONDecoder().decode(List.self, from: channelList(server)).data.channels
        XCTAssertTrue(model.hasUnreadThreads(in: [93, 94])); XCTAssertFalse(model.hasUnreadThreads(in: [94]))
        try await model.markThreadsRead(in: [93, 94])
        XCTAssertEqual(writes.map { $0["channel_id"] }, ["93"]); XCTAssertEqual(writes[0]["method"], "view"); XCTAssertNil(writes[0]["thread_id"])
        XCTAssertFalse(model.hasUnreadThreads(in: [93])); XCTAssertTrue(model.hasUnreadThreads(in: [95]), "A conversation outside the filter stays unread")
        try await model.markThreadsRead(in: [95])
        XCTAssertFalse(model.hasUnreadThreads(in: [95]), "The server's counts settle a lost reply")
        XCTAssertEqual(writes.count, 2)
    }
    func testMarkAllAsReadKeepsRepliesThatArriveMeanwhileAndReportsUnchangedCounts() async throws {
        var refuse = false
        ThreadCollectionStub.handler = { fields in
            if fields["api"] == "SYNO.Chat.Post.Subscribe" { return Data((refuse ? #"{"success":false,"error":{"code":400}}"# : #"{"success":true}"#).utf8) }
            return try self.channelList([93: refuse ? ["1": 5] : [:]])
        }
        let model = try await model(); model.channels[0].unread_thread = ["1": 2]
        let written = expectation(description: "Marked"); ThreadCollectionStub.holdChannelReads = true
        let handler = ThreadCollectionStub.handler
        ThreadCollectionStub.handler = { fields in if fields["api"] == "SYNO.Chat.Channel" { written.fulfill() }; return try handler!(fields) }
        let marking = Task { try await model.markThreadsRead(in: [93]) }
        await fulfillment(of: [written], timeout: 2); ThreadCollectionStub.holdChannelReads = false
        model.channels[0].unread_thread = ["1": 3]
        ThreadCollectionStub.held?.finish(try channelList([93: [:]])); try await marking.value
        XCTAssertEqual(model.channels[0].unread_thread, ["1": 3])
        ThreadCollectionStub.handler = handler; refuse = true; model.channels[0].unread_thread = ["1": 5]
        do { try await model.markThreadsRead(in: [93]); XCTFail("Hid threads the server still counts as unread") } catch { }
        XCTAssertEqual(model.channels[0].unread_thread, ["1": 5])
    }
    func testOverlappingFollowAndUnfollowKeepBothResultsAndAnIncomingUnreadCount() async throws {
        let firstRead = expectation(description: "First confirmation pending")
        var subscriptions = Set([2])
        var methods: [String] = []
        ThreadCollectionStub.handler = { fields in
            let method = try XCTUnwrap(fields["method"])
            methods.append(method)
            if fields["api"] == "SYNO.Chat.Post.Subscribe" {
                let id = try XCTUnwrap(fields["post_id"].flatMap(Int.init))
                if method == "create" { subscriptions.insert(id) } else { subscriptions.remove(id) }
                return Data(#"{"success":true}"#.utf8)
            }
            if ThreadCollectionStub.holdChannelReads { firstRead.fulfill() }
            return try JSONSerialization.data(withJSONObject: ["success": true, "data": ["channels": [
                ["channel_id": 93, "name": "Peter", "type": "anonymous", "encrypted": false,
                 "unread": 0, "unread_thread": ["1": 1], "subscribes": subscriptions.sorted()]
            ]]])
        }
        let model = try await model(subscriptions: [2])
        let first = try post(1), second = try post(2)
        ThreadCollectionStub.holdChannelReads = true
        let pending = Task { await model.setThreadSubscription(first, enabled: true) }
        await fulfillment(of: [firstRead], timeout: 2)
        ThreadCollectionStub.holdChannelReads = false
        model.channels[0].unread_thread = ["1": 5]
        let unfollowed = await model.setThreadSubscription(second, enabled: false)
        ThreadCollectionStub.held?.finish(Data(#"{"success":true,"data":{"channels":[{"channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0,"unread_thread":{"1":1},"subscribes":[1,2]}]}}"#.utf8))
        let followed = await pending.value
        XCTAssertTrue(followed)
        XCTAssertTrue(unfollowed)
        XCTAssertEqual(model.channels[0].subscribes, [1])
        XCTAssertEqual(model.channels[0].unread_thread, ["1": 5])
        XCTAssertEqual(methods, ["create", "list", "delete", "list"])
    }

    func testThreadRemovedDuringConfirmationCannotBeRestoredByOldChannelList() async throws {
        let started = expectation(description: "Channel read started")
        ThreadCollectionStub.holdChannelReads = true
        ThreadCollectionStub.handler = { fields in
            if fields["api"] == "SYNO.Chat.Channel" { started.fulfill() }
            return Data(#"{"success":true}"#.utf8)
        }
        let model = try await model()
        let root = try post(1)
        let task = Task { await model.setThreadSubscription(root, enabled: false) }
        await fulfillment(of: [started], timeout: 2)
        model.channels.removeAll()
        ThreadCollectionStub.held?.finish(Data(#"{"success":true,"data":{"channels":[{"channel_id":93,"name":"Removed","type":"private","encrypted":false,"unread":0,"subscribes":[]}]}}"#.utf8))
        let confirmed = await task.value
        XCTAssertFalse(confirmed)
        XCTAssertTrue(model.channels.isEmpty)
        XCTAssertTrue(model.pendingMessageActions.isEmpty)
    }

    func testRejectedSubscriptionDoesNotReadOrChangeLocalState() async throws {
        var methods: [String] = []
        ThreadCollectionStub.handler = { fields in
            methods.append(try XCTUnwrap(fields["method"]))
            return Data(#"{"success":false,"error":{"code":105}}"#.utf8)
        }
        let model = try await model()
        let root = try post(1)
        let confirmed = await model.setThreadSubscription(root, enabled: false)
        XCTAssertFalse(confirmed)
        XCTAssertEqual(model.followsThread(root), true)
        XCTAssertEqual(methods, ["delete"])
        XCTAssertNotNil(model.error)
    }

    func testSignOutDuringSubscriptionWriteCannotReadOldAccountChannels() async throws {
        let started = expectation(description:"Write started");ThreadCollectionStub.holdWrites = true
        ThreadCollectionStub.handler = { fields in XCTAssertEqual(fields["method"],"delete");started.fulfill();return Data(#"{"success":true}"#.utf8) }
        let model = try await model();let root = try post(1)
        let task = Task { await model.setThreadSubscription(root,enabled:false) }
        await fulfillment(of:[started],timeout:2);model.signOutLocally()
        ThreadCollectionStub.held?.finish(Data(#"{"success":true}"#.utf8));let result = await task.value
        XCTAssertFalse(result);XCTAssertTrue(model.channels.isEmpty);XCTAssertNil(model.error)
    }
    func testForeignChannelRootFailsAPIValidation() async throws {
        ThreadCollectionStub.handler = { _ in Data(#"{"success":true,"data":{"search_results":[{"post_id":1,"channel_id":94,"creator_id":10,"message":"Synthetic","type":"normal","create_at":1000}],"related_posts":[],"total":1}}"#.utf8) }
        let api = try await api()
        do { _ = try await api.threadCollection(channelID:93);XCTFail("Cross-channel root accepted") } catch ChatAPIError.invalidResponse { }
    }
}

private final class ThreadCollectionStub: URLProtocol {
    static var handler:(([String:String]) throws -> Data)?
    static var holdWrites = false
    static var holdChannelReads = false
    static var holdMemberReads = false
    static var held:ThreadCollectionStub?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.path.contains("SYNO.API.Info") {
            finish(Data(#"{"success":true,"data":{"SYNO.Chat.Channel.Member":{"path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"},"SYNO.Chat.Post":{"path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"},"SYNO.Chat.Post.Subscribe":{"path":"entry.cgi","minVersion":1,"maxVersion":2,"requestFormat":"JSON"},"SYNO.Chat.Channel":{"path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"}}}"#.utf8));return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:2048)
            while stream.hasBytesAvailable { let count = stream.read(&buffer,maxLength:buffer.count);if count <= 0 { break };data.append(contentsOf:buffer.prefix(count)) }
        }
        var parts = URLComponents();parts.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        let fields = Dictionary((parts.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last })
        do {
            let hold = (Self.holdWrites && fields["api"] == "SYNO.Chat.Post.Subscribe")
                || (Self.holdChannelReads && fields["api"] == "SYNO.Chat.Channel")
                || (Self.holdMemberReads && fields["api"] == "SYNO.Chat.Channel.Member")
            if hold {
                Self.held = self
                _ = try Self.handler?(fields)
                return
            }
            finish(try Self.handler?(fields) ?? Data(#"{"success":true}"#.utf8))
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    func finish(_ data:Data) {
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
