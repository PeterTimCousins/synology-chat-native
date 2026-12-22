import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatArchiveTests:XCTestCase {
    override func setUp() { super.setUp();ArchiveProtocol.reset() }
    private func api() async throws -> ChatAPIClient {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [ArchiveProtocol.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://archive-fixture.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:config));try await api.discover();return api
    }
    private func archive(_ mutate:((inout [String:Any])->Void)? = nil) throws -> ChatArchive {
        var value = ArchiveProtocol.record;mutate?(&value);return try JSONDecoder().decode(ChatArchive.self,from:JSONSerialization.data(withJSONObject:value))
    }
    func testNamesAndArchiveScopeUseObservedReadOnlyWireContract() async throws {
        let api = try await api();let name = "Literal <archive> & name"
        let names = try await api.archiveNames(kind:.private);XCTAssertEqual(names,[name])
        let values = try await api.archives(kind:.private,name:name)
        XCTAssertEqual(values.map(\.id),[6]);XCTAssertEqual(ArchiveProtocol.calls.map { $0["method"]! },["list_name","list"])
        XCTAssertEqual(ArchiveProtocol.calls.last?["channel_name"],"\"Literal <archive> & name\"")
        XCTAssertTrue(ArchiveProtocol.calls.allSatisfy { $0["type"] == "\"private\"" && $0["version"] == "1" })
    }
    func testArchivedPostReadsAlwaysCarryArchiveAndChannelIDs() async throws {
        let api = try await api(),source = try archive();let posts = try await api.archivePosts(source,anchor:30)
        XCTAssertEqual(posts.map(\.id),[10,20]);let fields = try XCTUnwrap(ArchiveProtocol.calls.last)
        XCTAssertEqual(fields["archive_id"],"6");XCTAssertEqual(fields["channel_id"],"4");XCTAssertEqual(fields["post_id"],"30");XCTAssertEqual(fields["prev_count"],"30");XCTAssertEqual(fields["next_count"],"0")
        XCTAssertFalse(fields.keys.contains("last_view_at"))
    }
    func testForwardArchivePageUsesScopedCursorAndValidatesEvenExcludedRows() async throws {
        let api = try await api(), source = try archive()
        ArchiveProtocol.posts = [ArchiveProtocol.post(10),ArchiveProtocol.post(20),ArchiveProtocol.post(30)]
        for i in 1...2 { ArchiveProtocol.posts[i]["thread_id"] = 10 }
        let next = try await api.archivePosts(source,anchor:20,direction:.newer,threadID:10)
        XCTAssertEqual(next.map(\.id),[30])
        let fields = try XCTUnwrap(ArchiveProtocol.calls.last)
        XCTAssertEqual(fields["channel_id"],"4")
        XCTAssertEqual(fields["archive_id"],"6")
        XCTAssertEqual(fields["thread_id"],"10")
        XCTAssertEqual(fields["post_id"],"20")
        XCTAssertEqual(fields["prev_count"],"0")
        XCTAssertEqual(fields["next_count"],"30")
        let count = ArchiveProtocol.calls.count
        let end = try await api.archivePosts(source,anchor:30,direction:.newer,threadID:10)
        XCTAssertTrue(end.isEmpty)
        XCTAssertEqual(ArchiveProtocol.calls.count,count)
        ArchiveProtocol.posts[0]["channel_id"] = 99
        do {
            _ = try await api.archivePosts(source,anchor:20,direction:.newer,threadID:10)
            XCTFail("Unexpected channel in a filtered root echo")
        } catch ChatAPIError.invalidResponse { }
    }

    func testCrossChannelAndOutOfPeriodPostsFailClosed() async throws {
        let api = try await api(),source = try archive()
        for field in ["channel_id","post_id","create_at"] {
            ArchiveProtocol.posts = [ArchiveProtocol.post(20)];ArchiveProtocol.posts[0][field] = field == "channel_id" ? 999 : 9999
            do { _ = try await api.archivePosts(source);XCTFail("Accepted mismatched \(field)") } catch { }
        }
    }
    func testDuplicateAndNonProgressingPageHandling() async throws {
        let api = try await api(),source = try archive()
        ArchiveProtocol.posts = [ArchiveProtocol.post(20),ArchiveProtocol.post(20)]
        do { _ = try await api.archivePosts(source);XCTFail("Accepted duplicate") } catch { }
        ArchiveProtocol.posts = [ArchiveProtocol.post(20)]
        let end = try await api.archivePosts(source,anchor:20);XCTAssertTrue(end.isEmpty)
    }
    func testEncryptedAndInvalidPeriodAreRejectedBeforePostRequest() async throws {
        let api = try await api()
        for value in [try archive { v in var props = v["props"] as! [String:Any];var channel = props["channel"] as! [String:Any];channel["encrypted"] = true;props["channel"] = channel;v["props"] = props },try archive { $0["post_end"] = 500 }] {
            XCTAssertFalse(value.isReadable)
            do { _ = try await api.archivePosts(value);XCTFail("Unsupported archive read") } catch { }
        }
        XCTAssertTrue(ArchiveProtocol.calls.isEmpty)
    }
    func testMissingAndEncryptedFreshArchivePreventPostFetch() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false),source = try archive();model.connected = true
        defer { model.signOutLocally() }
        ArchiveProtocol.records = []
        do { _ = try await model.loadArchivePosts(kind:.private,name:"x",archive:source);XCTFail("Missing archive read") } catch { }
        XCTAssertTrue(ArchiveProtocol.calls.allSatisfy { $0["api"] == "SYNO.Chat.Archive" })
        var encrypted = ArchiveProtocol.record;var props = encrypted["props"] as! [String:Any];var channel = props["channel"] as! [String:Any];channel["encrypted"] = true;props["channel"] = channel;encrypted["props"] = props;ArchiveProtocol.records = [encrypted]
        do { _ = try await model.loadArchivePosts(kind:.private,name:"x",archive:source);XCTFail("Encrypted archive read") } catch { }
        XCTAssertTrue(ArchiveProtocol.calls.allSatisfy { $0["api"] == "SYNO.Chat.Archive" })
    }
    func testArchiveBrowsingDoesNotChangeLiveSelectionOrDraft() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false);model.connected = true;model.selection = 93;model.draft = "Unsent live draft"
        defer { model.signOutLocally() }
        let values = try await model.loadArchives(kind:.private,name:"x");_ = try await model.loadArchivePosts(kind:.private,name:"x",archive:values[0])
        XCTAssertEqual(model.selection,93);XCTAssertEqual(model.draft,"Unsent live draft");XCTAssertTrue(model.posts.isEmpty)
        XCTAssertFalse(ArchiveProtocol.calls.contains { ["set","enter","read","delete"].contains($0["method"] ?? "") })
    }
    func testSignOutDuringArchiveLookupCannotReturnOldAccountNames() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false);model.connected = true
        ArchiveProtocol.observer = { _ in model.signOutLocally() }
        do { _ = try await model.loadArchiveNames(kind:.private);XCTFail("Old account names returned") } catch is CancellationError { } catch { XCTFail("Expected session cancellation") }
    }
    func testSignOutBeforeFreshArchiveResponsePreventsPostDispatch() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false),source = try archive();model.connected = true
        ArchiveProtocol.observer = { _ in model.signOutLocally() }
        do { _ = try await model.loadArchivePosts(kind:.private,name:"x",archive:source);XCTFail("Old account post returned") } catch is CancellationError { } catch { XCTFail("Expected session cancellation") }
        XCTAssertEqual(ArchiveProtocol.calls.count,1);XCTAssertEqual(ArchiveProtocol.calls.first?["api"],"SYNO.Chat.Archive")
    }
    func testEarlierGalleryReadRejectsAWithdrawnPeriodAndCanRetryFromOriginalCursor() async throws {
        let api = try await api(), source = try archive()
        let model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false)
        model.connected = true
        model.selection = 93
        model.draft = "Unsent live draft"
        defer { model.signOutLocally() }
        ArchiveProtocol.posts = [ArchiveProtocol.post(20)]
        // Withdraw the period after the first, text-only page has been returned.
        ArchiveProtocol.observer = { endpoint in
            if endpoint == "SYNO.Chat.Post" { ArchiveProtocol.records = [] }
        }
        do {
            _ = try await model.adjacentArchiveImage(kind:.private,name:"x",archive:source,from:30,direction:.older,threadID:nil)
            XCTFail("Gallery should discard the partial read")
        } catch ChatAPIError.invalidResponse { }
        XCTAssertEqual(ArchiveProtocol.calls.map { $0["api"] },["SYNO.Chat.Archive","SYNO.Chat.Post","SYNO.Chat.Archive"])
        ArchiveProtocol.observer = nil
        ArchiveProtocol.records = [ArchiveProtocol.record]
        var image = ArchiveProtocol.post(10)
        image["type"] = "file"
        image["file_props"] = ["name":"Older.png","is_image":true,"size":100]
        ArchiveProtocol.posts.append(image)
        let retried = try await model.adjacentArchiveImage(kind:.private,name:"x",archive:source,from:30,direction:.older,threadID:nil)
        XCTAssertEqual(retried.image?.id,10)
        XCTAssertEqual(model.selection,93)
        XCTAssertEqual(model.draft,"Unsent live draft")
        XCTAssertTrue(model.posts.isEmpty)
    }
    func testArchivedThreadWireScopeAndCursorOverlap() async throws {
        let api = try await api(),source = try archive()
        ArchiveProtocol.posts = [ArchiveProtocol.post(10),ArchiveProtocol.post(20),ArchiveProtocol.post(30)]
        for index in 1...2 { ArchiveProtocol.posts[index]["thread_id"] = 10 }
        let replies = try await api.archivePosts(source,anchor:30,threadID:10)
        XCTAssertEqual(replies.map(\.id),[20]);XCTAssertEqual(ArchiveProtocol.calls.last?["archive_id"],"6");XCTAssertEqual(ArchiveProtocol.calls.last?["thread_id"],"10")
    }
    func testUnrelatedArchivedThreadRepliesAreRejected() async throws {
        let api = try await api(),source = try archive();ArchiveProtocol.posts = [ArchiveProtocol.post(20)];ArchiveProtocol.posts[0]["thread_id"] = 15
        do { _ = try await api.archivePosts(source,threadID:10);XCTFail("Cross-thread reply accepted") } catch { }
        XCTAssertEqual(ArchiveProtocol.calls.count,1)
    }
    func testInvalidThreadRootRejectedWithoutDispatch() async throws {
        let api = try await api(),source = try archive()
        for root:Int64 in [0,31] {
            do { _ = try await api.archivePosts(source,threadID:root);XCTFail("Out-of-period root") } catch { }
        }
        XCTAssertTrue(ArchiveProtocol.calls.isEmpty)
    }
    func testInclusiveArchiveStartAndNoEarlierDispatchAtBoundary() async throws {
        let api = try await api(),source = try archive { $0["post_id_start"] = 10 }
        let values = try await api.archivePosts(source);XCTAssertEqual(values.map(\.id),[10,20,30])
        let calls = ArchiveProtocol.calls.count
        let earlier = try await api.archivePosts(source,anchor:10);XCTAssertTrue(earlier.isEmpty);XCTAssertEqual(ArchiveProtocol.calls.count,calls)
        ArchiveProtocol.posts = [ArchiveProtocol.post(10),ArchiveProtocol.post(20)];ArchiveProtocol.posts[1]["thread_id"] = 10
        let replies = try await api.archivePosts(source,threadID:10);XCTAssertEqual(replies.map(\.id),[20])
    }
    func testArchiveSearchAlwaysUsesExplicitArchiveIDsAndLiteralKeyword() async throws {
        let api = try await api(),source = try archive()
        let page = try await api.searchArchives(scopes:[source],query:"literal <term> & \"quote\"",collection:.messages,offset:25)
        XCTAssertEqual(page.matches.map { $0.archive.id },[6,6,6]);XCTAssertEqual(page.position.offset,28)
        let fields = try XCTUnwrap(ArchiveProtocol.calls.last)
        XCTAssertEqual(fields["archives"],"[6]");XCTAssertEqual(fields["in"],"[]");XCTAssertEqual(fields["offset"],"25");XCTAssertEqual(fields["limit"],"25")
        XCTAssertFalse(fields.keys.contains("archive_id"));XCTAssertFalse(fields.keys.contains("channel_id"))
        XCTAssertEqual(try JSONDecoder().decode(String.self,from:Data(fields["keyword"]!.utf8)),"literal <term> & \"quote\"")
    }
    func testMessageSearchTotalAccountsForScopeAndEveryReturnedRecord() {
        let first = ChatSearchPagePosition(returned: 25, total: 119)
        XCTAssertEqual(first.readableTotal(visibleCount: 25, hasReadableChannelScope: true), 119)
        XCTAssertNil(first.readableTotal(visibleCount: 25, hasReadableChannelScope: false))
        XCTAssertNil(first.readableTotal(visibleCount: 24, hasReadableChannelScope: true))

        let last = ChatSearchPagePosition(start: 25, returned: 2, total: 27)
        XCTAssertEqual(last.readableTotal(visibleCount: 27, hasReadableChannelScope: false), 27)
        XCTAssertNil(last.readableTotal(visibleCount: 26, hasReadableChannelScope: true))
        for position in [ChatSearchPagePosition(returned: 25), .init(returned: 25, total: 24),
                         .init(start: 25, returned: 0, total: 119)] {
            XCTAssertNil(position.readableTotal(visibleCount: 25, hasReadableChannelScope: true))
        }
        XCTAssertEqual(ChatSearchPagePosition(total: 0).readableTotal(visibleCount: 0, hasReadableChannelScope: false), 0)
    }

    func testFirstMessageSearchPageShowsNewestFirstAndLaterPagesPreserveReadingOrder() throws {
        func post(_ id: Int64, created: Int) throws -> ChatPost {
            var row = ArchiveProtocol.post(id)
            row["create_at"] = created
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row))
        }
        var results = ChatMessageSearchResults()
        let first = try [post(10, created: 1000), post(30, created: 3000), post(20, created: 2000), post(40, created: 3000)]
        results.append(.init(scopedPosts: first, position: .init(returned: first.count, total: 7)))
        XCTAssertEqual(results.rows.map(\.id), [40, 30, 20, 10])
        let more = try [post(20, created: 2000), post(50, created: 4000), post(60, created: 4000)]
        results.append(.init(scopedPosts: more, position: .init(start: first.count, returned: more.count, total: 7)))
        XCTAssertEqual(results.rows.map(\.id), [40, 30, 20, 10, 50, 60])
        XCTAssertEqual(results.position.offset, 7)
    }

    func testOverlappingMessageSearchResultsKeepRankAndNewestDatedVersion() throws {
        func message(_ id: Int, channel: Int = 4, revision: Int? = nil, text: String) throws -> ChatPost {
            var row = ArchiveProtocol.post(Int64(id))
            row["channel_id"] = channel
            row["message"] = text
            if let revision { row["update_at"] = revision }
            else { row.removeValue(forKey: "update_at") }
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let initial = try message(20, revision: 1, text: "First caption")
        let newer = try message(20, revision: 3, text: "Updated caption")
        let other = try message(10, text: "Second result")
        var results = ChatMessageSearchResults()
        results.append(.init(scopedPosts: [initial, other], position: .init(returned: 2, total: 9)))
        let finalPage = try [
            message(30, text: "Third result"), newer, message(20, revision: 2, text: "Late older edit"),
            message(20, revision: 3, text: "Same timestamp"), message(20, channel: 9, revision: 4, text: "Different channel"),
            message(20, text: "Undated"), message(10, revision: 1, text: "Previously undated")
        ]
        results.append(.init(scopedPosts: finalPage, position: .init(start: 2, returned: finalPage.count, total: 9)))
        XCTAssertEqual(results.rows.map(\.id), [10, 20, 30])
        XCTAssertEqual(results.rows.map(\.message), ["Second result", "Updated caption", "Third result"])
        XCTAssertEqual(results.position.offset, 9)
        XCTAssertFalse(results.position.hasMore)
    }

    func testMessageSearchRetriesFailedOffsetWithSubmittedQuery() async throws {
        let model = NativeChatPreviewModel(client:try await api(),restoreNotificationPreference:false)
        model.connected = true
        defer { model.signOutLocally() }
        ArchiveProtocol.searchPosts = [ArchiveProtocol.post(10)]
        ArchiveProtocol.searchTotal = 2
        model.channels = try [searchChannel(4)]
        var results = ChatMessageSearchResults()
        func load() async throws {
            let start = results.position.offset
            let page = try await model.readableMessageSearchPage(query: "fixture", channelID: 4, offset: start, hashtag: nil, filters: .init())
            results.append(page)
        }
        try await load()
        ArchiveProtocol.failSearch = true
        do { try await load(); XCTFail("Expected the second request to fail") }
        catch let error as ChatAPIError {
            guard case .server(117) = error else { throw error }
        }
        XCTAssertEqual(results.rows.map(\.id),[10])
        XCTAssertTrue(results.position.hasMore)
        ArchiveProtocol.failSearch = false
        ArchiveProtocol.searchPosts = [ArchiveProtocol.post(20)]
        try await load()
        XCTAssertEqual(results.rows.map(\.id),[10,20])
        XCTAssertFalse(results.position.hasMore)
        XCTAssertEqual(ArchiveProtocol.calls.compactMap { $0["offset"] },["0","1","1"])
        XCTAssertTrue(ArchiveProtocol.calls.allSatisfy { $0["in"] == "[4]" && $0["keyword"] == "\"fixture\"" })
    }
    private func searchChannel(_ id: Int64, joined: Bool = true) throws -> ChatChannel {
        try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: [
            "channel_id": id, "name": "Search fixture", "type": "public", "encrypted": false, "is_joined": joined, "unread": 0
        ]))
    }

    func testGlobalCountBoundsExcludeUnreadableChannelsAndRejectDuplicateRows() throws {
        let local = ArchiveProtocol.post(12)
        var other = ArchiveProtocol.post(14)
        other["channel_id"] = 5
        let posts = try JSONDecoder().decode([ChatPost].self, from: JSONSerialization.data(withJSONObject: [local, other]))
        var results = ChatMessageSearchResults()
        results.append(.init(scopedPosts: posts, position: .init(returned: 3, total: 8)))
        XCTAssertEqual(results.globalCountUpperBound(in: [4, 5], visibleCount: 2), 7)
        results.removeAll { $0.channel_id == 5 }
        XCTAssertEqual(results.globalCountUpperBound(in: [4], visibleCount: 1), 6)
        results.append(.init(scopedPosts: [posts[0]], position: .init(start: 3, returned: 1, total: 8)))
        XCTAssertNil(results.globalCountUpperBound(in: [4], visibleCount: 1))
    }

    func testGlobalSearchCountUsesDisjointReadableGroupsAndOriginalFilters() async throws {
        let model = NativeChatPreviewModel(client: try await api(), restoreNotificationPreference: false)
        model.connected = true
        model.channels = try (1...103).map { try searchChannel(Int64($0), joined: $0 != 2) }
        defer { model.signOutLocally() }
        var filters = ChatSearchFilters()
        filters.authorIDs = [10]
        filters.fileTypes = ["pdf"]
        let query = ChatSearchQuery(keyword: "review", filters: filters)
        ArchiveProtocol.countResponse = { fields in
            let lastGroup = fields["in"] == "[102,103]"
            var post = ArchiveProtocol.post(9)
            post["channel_id"] = lastGroup ? 102 : 1
            return ["search_results": [post], "total": lastGroup ? 7 : 19]
        }
        let scope = model.readableSearchChannelIDs
        let total = try await model.globalSearchTotal(for: query, in: scope, upperBound: 30)
        XCTAssertEqual(total, 26)
        let calls = ArchiveProtocol.calls
        let groups = try calls.map { try JSONDecoder().decode([Int64].self, from: Data(XCTUnwrap($0["in"]).utf8)) }
        XCTAssertEqual(groups.map(\.count), [100, 2])
        XCTAssertEqual(groups.flatMap { $0 }, (1...103).map(Int64.init).filter { $0 != 2 })
        XCTAssertTrue(calls.allSatisfy {
            $0["limit"] == "1" && $0["offset"] == "0" && $0["keyword"] == "\"review\"" && $0["from"] == "[10]" && $0["file_type"] == "[\"pdf\"]"
        })
    }

    func testGlobalSearchCountRejectsStaleScopeAndInconsistentTotals() async throws {
        let model = NativeChatPreviewModel(client: try await api(), restoreNotificationPreference: false)
        model.connected = true
        model.channels = try [searchChannel(4), searchChannel(5)]
        defer { model.signOutLocally() }
        let query = ChatSearchQuery(keyword: "fixture", filters: .init())
        let scope = model.readableSearchChannelIDs
        var foreign = ArchiveProtocol.post(9)
        foreign["channel_id"] = 6
        for response: [String: Any] in [
            ["search_results": [foreign], "total": 8], ["search_results": [], "total": 4],
            ["search_results": [ArchiveProtocol.post(9)], "total": 11], ["search_results": []]
        ] {
            ArchiveProtocol.countResponse = { _ in response }
            do { _ = try await model.globalSearchTotal(for: query, in: scope, upperBound: 10); XCTFail("Invalid count accepted") }
            catch ChatAPIError.invalidResponse { }
        }
        ArchiveProtocol.countResponse = { _ in ["search_results": [], "total": 0] }
        ArchiveProtocol.observer = { _ in model.channels.removeLast() }
        do { _ = try await model.globalSearchTotal(for: query, in: scope, upperBound: 10); XCTFail("Retired scope accepted") }
        catch is CancellationError { }
        ArchiveProtocol.observer = nil
        let calls = ArchiveProtocol.calls.count
        do { _ = try await model.globalSearchTotal(for: query, in: scope, upperBound: 10); XCTFail("Retired scope sent") }
        catch is CancellationError { }
        XCTAssertEqual(ArchiveProtocol.calls.count, calls)
        let empty = try await model.globalSearchTotal(for: query, in: model.readableSearchChannelIDs, upperBound: 10)
        XCTAssertEqual(empty, 0)
        model.channels.removeAll()
        let before = ArchiveProtocol.calls.count
        let page = try await model.readableMessageSearchPage(query: "fixture", channelID: nil, offset: 0, hashtag: nil, filters: .init())
        XCTAssertEqual(page.position.total, 0)
        XCTAssertFalse(page.position.hasMore)
        XCTAssertEqual(ArchiveProtocol.calls.count, before)
    }

    func testMessageSearchUsesSubmittedConversationAndRawOffsetForFilteredPages() async throws {
        let model = NativeChatPreviewModel(client: try await api(), restoreNotificationPreference: false)
        model.connected = true; model.channels = try [searchChannel(4), searchChannel(5), searchChannel(6, joined: false)]
        defer { model.signOutLocally() }
        var foreign = ArchiveProtocol.post(20); foreign["channel_id"] = 5
        var inaccessible = ArchiveProtocol.post(30); inaccessible["channel_id"] = 6
        var deleted = ArchiveProtocol.post(40); deleted["delete_at"] = 2000
        ArchiveProtocol.searchPosts = [foreign, inaccessible, deleted]
        ArchiveProtocol.searchTotal = 4
        let first = try await model.readableMessageSearchPage(query: "fixture", channelID: 4, offset: 0, hashtag: nil, filters: .init())
        XCTAssertTrue(first.rows.isEmpty)
        XCTAssertEqual(first.position.offset, 3)
        XCTAssertTrue(first.position.hasMore)
        ArchiveProtocol.searchPosts = [ArchiveProtocol.post(10)]
        let last = try await model.readableMessageSearchPage(query: "fixture", channelID: 4, offset: first.position.offset, hashtag: nil, filters: .init())
        XCTAssertEqual(last.rows.map(\.id), [10])
        XCTAssertFalse(last.position.hasMore)
        XCTAssertEqual(ArchiveProtocol.calls.compactMap { $0["offset"] }, ["0", "3"])

        ArchiveProtocol.searchPosts = [ArchiveProtocol.post(10), foreign, inaccessible]
        var filters = ChatSearchFilters(); filters.channelIDs = [5]
        let explicit = try await model.readableMessageSearchPage(query: "fixture", channelID: 4, offset: 0, hashtag: nil, filters: filters)
        XCTAssertEqual(explicit.rows.map(\.id), [20])
        XCTAssertEqual(ArchiveProtocol.calls.last?["in"], "[5]")
        let global = try await model.readableMessageSearchPage(query: "fixture", channelID: nil, offset: 0, hashtag: nil, filters: .init())
        XCTAssertEqual(global.rows.map(\.id), [10, 20])
    }

    func testSearchPageDeletionRemovesItsThreadAndSuppressesLaterEchoesInThatConversation() async throws {
        let model = NativeChatPreviewModel(client: try await api(), restoreNotificationPreference: false)
        model.connected = true
        model.channels = try [searchChannel(4), searchChannel(5), searchChannel(6, joined: false)]
        defer { model.signOutLocally() }
        let root = ArchiveProtocol.post(10)
        var reply = ArchiveProtocol.post(11)
        reply["thread_id"] = 10
        var otherReply = ArchiveProtocol.post(12)
        otherReply["thread_id"] = 10
        otherReply["channel_id"] = 5
        let keep = ArchiveProtocol.post(20)
        var deletedRoot = root
        deletedRoot["delete_at"] = 2000
        var inaccessibleDeletion = keep
        inaccessibleDeletion["channel_id"] = 6
        inaccessibleDeletion["delete_at"] = 2000
        var results = ChatMessageSearchResults()
        func next(_ rows: [[String: Any]]) async throws -> ReadableMessageSearchPage {
            ArchiveProtocol.searchPosts = rows
            ArchiveProtocol.searchTotal = 10
            return try await model.readableMessageSearchPage(query: "fixture", channelID: nil,
                offset: results.position.offset, hashtag: nil, filters: .init())
        }
        results.append(try await next([root, reply, otherReply, keep]))
        let deletionPage = try await next([reply, deletedRoot, inaccessibleDeletion])
        XCTAssertTrue(deletionPage.rows.isEmpty)
        XCTAssertEqual(deletionPage.deletedByChannel, [4: [10]])
        results.append(deletionPage)
        XCTAssertEqual(results.rows.map(\.id), [20, 12])
        results.append(try await next([root, reply, keep]))
        XCTAssertEqual(results.rows.map(\.id), [20, 12])
        XCTAssertEqual(results.position.offset, 10)
        XCTAssertFalse(results.position.hasMore)
        XCTAssertTrue(model.deletedPostIDs.isEmpty)
        results = ChatMessageSearchResults()
        results.append(try await next([root, reply]))
        XCTAssertEqual(results.rows.map(\.id), [11, 10])
    }

    func testAccessChangeDuringMessageSearchDiscardsResponseAndPreventsAnotherRead() async throws {
        let model = NativeChatPreviewModel(client: try await api(), restoreNotificationPreference: false)
        let left = try searchChannel(4, joined: false)
        model.connected = true; model.channels = try [searchChannel(4)]
        defer { model.signOutLocally() }
        ArchiveProtocol.observer = { _ in model.channels = [left] }
        do {
            _ = try await model.readableMessageSearchPage(query: "fixture", channelID: 4, offset: 0, hashtag: nil, filters: .init())
            XCTFail("A request issued before leaving the conversation published its results")
        } catch is CancellationError { }
        do {
            _ = try await model.readableMessageSearchPage(query: "fixture", channelID: 4, offset: 0, hashtag: nil, filters: .init())
            XCTFail("An unavailable conversation was searched")
        } catch ChatAPIError.unsupportedAPI { }
        XCTAssertEqual(ArchiveProtocol.calls.count, 1)
    }

    func testRepeatedArchivePageAdvancesToUnseenMatch() async throws {
        let api = try await api(), source = try archive()
        ArchiveProtocol.searchTotal = 51
        ArchiveProtocol.searchPosts = (1...25).map { ArchiveProtocol.post(Int64($0)) }
        var results = ChatSearchResults<ChatArchiveMatch>()
        for pageNumber in 1...3 {
            if pageNumber == 3 { ArchiveProtocol.searchPosts = [ArchiveProtocol.post(26)] }
            let page = try await api.searchArchives(scopes:[source],query:"fixture",collection:.messages,offset:results.position.offset)
            results.append(page.matches, endingAt:page.position)
            XCTAssertEqual(results.position.hasMore,pageNumber < 3)
            XCTAssertEqual(results.rows.count,pageNumber == 3 ? 26 : 25)
        }
        XCTAssertEqual(results.rows.map { $0.post.id },(1...26).map(Int64.init))
        XCTAssertEqual(ArchiveProtocol.calls.compactMap { $0["offset"] },["0","25","50"])
        XCTAssertTrue(ArchiveProtocol.calls.allSatisfy { $0["archives"] == "[6]" })
    }
    func testArchivedCollectionFiltersMatchOfficialContract() async throws {
        let api = try await api(),source = try archive()
        for category in [ChatArchiveCollection.pinned,.saved,.files,.links] {
            _ = try await api.searchArchives(scopes:[source],query:"",collection:category)
            let fields = ArchiveProtocol.calls.last!
            switch category {
            case .pinned:XCTAssertEqual(fields["has"],"[\"pin\"]");XCTAssertEqual(fields["sort_by_array"],"[\"is_sticky\",\"last_pin_at\"]")
            case .saved:XCTAssertEqual(fields["has"],"[\"star\"]")
            case .files:XCTAssertEqual(fields["post_type"],"[\"file\"]");XCTAssertEqual(fields["sort_by"],"\"create_at\"")
            case .links:XCTAssertEqual(fields["has"],"[\"url\"]")
            default:break
            }
            XCTAssertEqual(fields["archives"],"[6]")
        }
    }
    func testTypedOperatorsJoinTheCollectionAndStayInTheArchive() async throws {
        let api = try await api(),source = try archive(),users = [ChatSearchEntity(id:10,label:"Peter",aliases:["Peter"])]
        let query = try ChatSearchQuery.archive("report from:Peter @Peter #Topic has:url has:pin has:bookmark filetype:PDF after:2020-01-02 before:2020-02-03",users:users)
        _ = try await api.searchArchives(scopes:[source],query:query.keyword,collection:.pinned,filters:query.filters)
        let fields = try XCTUnwrap(ArchiveProtocol.calls.last)
        XCTAssertEqual(fields["keyword"],"\"report\"");XCTAssertEqual(fields["from"],"[10]");XCTAssertEqual(fields["mention"],"[10]")
        XCTAssertEqual(fields["hashtag"],"[\"Topic\"]");XCTAssertEqual(fields["has"],"[\"pin\",\"url\",\"star\"]");XCTAssertEqual(fields["file_type"],"[\"pdf\"]")
        XCTAssertNotNil(fields["after"].flatMap(Int64.init));XCTAssertNotNil(fields["before"].flatMap(Int64.init))
        XCTAssertEqual(fields["archives"],"[6]");XCTAssertEqual(fields["in"],"[]");XCTAssertEqual(fields["sort_by"],"\"last_pin_at\"")
        let calls = ArchiveProtocol.calls.count
        let polls = try ChatSearchQuery.archive("has:vote",users:users)
        do { _ = try await api.searchArchives(scopes:[source],query:"",collection:.files,filters:polls.filters);XCTFail("Files tab widened to polls") } catch is ChatTransferError { }
        XCTAssertEqual(ArchiveProtocol.calls.count,calls)
        _ = try await api.searchArchives(scopes:[source],query:"",collection:.messages,filters:polls.filters)
        XCTAssertEqual(ArchiveProtocol.calls.last?["post_type"],"[\"vote\"]")
    }
    func testArchiveSearchExplainsConversationOperatorAndNeverSuggestsIt() throws {
        XCTAssertThrowsError(try ChatSearchQuery.archive("in:Peter report",users:[])) { XCTAssertTrue($0.localizedDescription.contains("in: does not work here"),$0.localizedDescription) }
        XCTAssertEqual(try ChatSearchQuery.archive("\"in:Peter\"",users:[]).keyword,"\"in:Peter\"","Quoted text stays literal")
        XCTAssertThrowsError(try ChatSearchQuery.archive(String(repeating:"x",count:1001),users:[]))
        XCTAssertEqual(ChatSearchQuery.archiveSuggestions(token:"",users:[]).map(\.id),["has:","before:","from:","after:","filetype:","@","#"])
        XCTAssertFalse(ChatSearchQuery.archiveSuggestions(token:"i",users:[]).contains { $0.id.hasPrefix("in:") })
        XCTAssertEqual(ChatSearchQuery.archiveSuggestions(token:"has:vo",users:[]).first?.replacement,"has:vote")
    }
    func testArchiveSearchFieldRunsOperatorsFromTheKeyboard() async throws {
        let api = try await api(),source = try archive()
        let model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false);model.connected = true;model.names = [10:"Synthetic Peter"]
        addTeardownBlock { @MainActor in model.signOutLocally() }
        let host = NSHostingView(rootView:NativeArchiveSearchView(model:model,kind:.private,name:ArchiveProtocol.names[0],scopes:[source],onOpen:{ _ in }))
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:800,height:620),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.alphaValue = 0;window.contentView = host;window.orderBack(nil)
        defer { window.contentView = nil;window.close() }
        func settle() async throws { for _ in 0..<12 { host.layoutSubtreeIfNeeded();try await Task.sleep(nanoseconds:20_000_000) } }
        func field(_ view:NSView)->NSSearchField? { (view as? NSSearchField) ?? view.subviews.lazy.compactMap(field).first }
        func search(_ text:String) async throws -> [String:String]? {
            let input = try XCTUnwrap(field(host));window.makeFirstResponder(input)
            let editor = try XCTUnwrap(input.currentEditor() as? NSTextView),coordinator = try XCTUnwrap(input.delegate as? NativeSearchTextField.Coordinator)
            editor.insertText(text,replacementRange:NSRange(location:0,length:editor.string.utf16.count));try await settle()
            let before = ArchiveProtocol.calls.filter { $0["method"] == "search" }.count
            XCTAssertTrue(coordinator.control(input,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))));try await settle()
            let calls = ArchiveProtocol.calls.filter { $0["method"] == "search" };return calls.count > before ? calls.last : nil
        }
        try await settle();XCTAssertEqual(field(host)?.accessibilityLabel(),"Search archived message text")
        let filtered = try await search("report has:url");XCTAssertEqual(filtered?["keyword"],"\"report\"");XCTAssertEqual(filtered?["has"],"[\"url\"]")
        // Return must also work while the previous search is still running.
        let input = try XCTUnwrap(field(host)),editor = try XCTUnwrap(input.currentEditor() as? NSTextView),coordinator = try XCTUnwrap(input.delegate as? NativeSearchTextField.Coordinator)
        for text in ["first","second"] {
            editor.insertText(text,replacementRange:NSRange(location:0,length:editor.string.utf16.count))
            for _ in 0..<3 { host.layoutSubtreeIfNeeded();await Task.yield() }
            XCTAssertTrue(coordinator.control(input,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))))
        }
        try await settle();XCTAssertEqual(ArchiveProtocol.calls.last { $0["method"] == "search" }?["keyword"],"\"second\"")
        let rejected = try await search("in:Somewhere report");XCTAssertNil(rejected,"in: must not reach the server")
        if let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] {
            func save(_ name:String) throws {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds));host.cacheDisplay(in:host.bounds,to:image)
                try XCTUnwrap(image.representation(using:.png,properties:[:])).write(to:URL(fileURLWithPath:folder).appendingPathComponent(name+".png"))
            }
            try save("archive-search-in")
            let input = try XCTUnwrap(field(host)),editor = try XCTUnwrap(input.currentEditor() as? NSTextView)
            editor.insertText("report has:",replacementRange:NSRange(location:0,length:editor.string.utf16.count));try await settle();try save("archive-search-suggestions")
        }
    }
    func testAHashtagInAnArchivedMessageSearchesTheArchive() async throws {
        let api = try await api(),source = try archive()
        let model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false);model.connected = true;model.names = [10:"Synthetic Peter"]
        addTeardownBlock { @MainActor in model.signOutLocally() }
        let host = NSHostingView(rootView:NativeArchiveSearchView(model:model,kind:.private,name:ArchiveProtocol.names[0],scopes:[source],onOpen:{ _ in },initialQuery:"#venue"))
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:800,height:620),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.alphaValue = 0;window.contentView = host;window.orderBack(nil)
        defer { window.contentView = nil;window.close() }
        for _ in 0..<12 { host.layoutSubtreeIfNeeded();try await Task.sleep(nanoseconds:20_000_000) }
        XCTAssertEqual(ArchiveProtocol.calls.last { $0["method"] == "search" }?["hashtag"],"[\"venue\"]")

        // Text links reach the search only where the archive offers one.
        var row = ArchiveProtocol.searchPosts[0];row["message"] = "Meet at #venue";row["hashtags_additional"] = [["hashtag":"added","user_id":10]]
        let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row))
        var searched:[String] = []
        func press(_ content:NativeArchivedMessageContent,_ label:String) async throws {
            let view = NSHostingView(rootView:content.frame(width:400,height:200).environment(\.accessibilityEnabled,true));window.contentView = view
            for _ in 0..<5 { view.layoutSubtreeIfNeeded();try await Task.sleep(nanoseconds:20_000_000) }
            var pending:[AnyObject] = [view],seen = Set<ObjectIdentifier>()
            while let node = pending.popLast() {
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityLabel?() == label { _ = node.accessibilityPerformPress?() }
                pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
        }
        try await press(.init(post:post,archive:source,model:model) { searched.append($0) },"#added")
        XCTAssertEqual(searched,["added"])
        XCTAssertEqual(ChatMessageFormatting.inline("Meet at #venue").runs.compactMap { $0.link.flatMap(ChatHashtags.tag) },["venue"])
    }
    func testMultipleArchivePeriodsMapEachSearchResultWithoutReordering() async throws {
        let api = try await api()
        let first = try archive { $0["post_id_end"] = 15 },second = try archive { $0["archive_id"] = 7;$0["post_id_start"] = 16 }
        let result = try await api.searchArchives(scopes:[first,second],query:"",collection:.messages)
        XCTAssertEqual(result.matches.map { $0.post.id },[10,20,30]);XCTAssertEqual(result.matches.map { $0.archive.id },[6,7,7])
        XCTAssertEqual(ArchiveProtocol.calls.last?["archives"],"[6,7]")
    }
    func testMissingEncryptedAndAmbiguousArchiveSearchScopesAreRejected() async throws {
        let api = try await api(),source = try archive(),other = try archive { $0["archive_id"] = 7 }
        do { _ = try await api.searchArchives(scopes:[],query:"",collection:.messages);XCTFail("Unscoped search") } catch { }
        do { _ = try await api.searchArchives(scopes:[source,other],query:"",collection:.messages);XCTFail("Ambiguous post mapped") } catch { }
        ArchiveProtocol.searchPosts[0]["channel_id"] = 99
        do { _ = try await api.searchArchives(scopes:[source],query:"",collection:.messages);XCTFail("Foreign channel post") } catch { }
    }
    func testArchiveSearchValidationRejectsOversizedPageAndKeyword() async throws {
        let api = try await api(),source = try archive()
        do { _ = try await api.searchArchives(scopes:[source],query:String(repeating:"x",count:1001),collection:.messages);XCTFail("Oversized keyword") } catch { }
        XCTAssertTrue(ArchiveProtocol.calls.isEmpty)
        ArchiveProtocol.searchPosts = (1...26).map { ArchiveProtocol.post(Int64($0)) }
        do { _ = try await api.searchArchives(scopes:[source],query:"",collection:.messages);XCTFail("Oversized page") } catch { }
    }
    func testSearchRevalidatesArchiveAndStopsOnAccountChangeBeforeDispatch() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false),source = try archive();model.connected = true
        ArchiveProtocol.observer = { _ in model.signOutLocally() }
        do { _ = try await model.searchArchivedMessages(kind:.private,name:"x",scopes:[source],query:"",collection:.saved);XCTFail("Old account search") } catch is CancellationError { } catch { XCTFail("Expected cancellation") }
        XCTAssertEqual(ArchiveProtocol.calls.count,1);XCTAssertEqual(ArchiveProtocol.calls.first?["api"],"SYNO.Chat.Archive")
    }
    func testOrdinarySearchContextRetainsLiveSelectionDraftAndArchiveScope() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false),source = try archive();model.connected = true;model.selection = 93;model.draft = "Keep me"
        defer { model.signOutLocally() }
        let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:ArchiveProtocol.post(20)))
        let result = try await model.archivedMessageContext(kind:.private,name:"x",match:.init(archive:source,post:post))
        XCTAssertNil(result.root);XCTAssertTrue(result.posts.contains { $0.id == 20 });XCTAssertEqual(model.selection,93);XCTAssertEqual(model.draft,"Keep me");XCTAssertTrue(model.posts.isEmpty)
        XCTAssertEqual(ArchiveProtocol.calls.last?["archive_id"],"6");XCTAssertEqual(ArchiveProtocol.calls.last?["post_id"],"20")
    }
    func testReplySearchContextResolvesArchivedRootAndExactReply() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false),source = try archive();model.connected = true
        defer { model.signOutLocally() }
        ArchiveProtocol.posts = [ArchiveProtocol.post(20),ArchiveProtocol.post(30)]
        for index in 0...1 { ArchiveProtocol.posts[index]["thread_id"] = 10 }
        let reply = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:ArchiveProtocol.posts[0]))
        let result = try await model.archivedMessageContext(kind:.private,name:"x",match:.init(archive:source,post:reply))
        XCTAssertEqual(result.root?.id,10);XCTAssertEqual(result.posts.map(\.id),[20,30]);XCTAssertEqual(ArchiveProtocol.calls.last?["thread_id"],"10")
        XCTAssertTrue(ArchiveProtocol.calls.filter { $0["api"] == "SYNO.Chat.Post" }.allSatisfy { $0["archive_id"] == "6" })
    }
    func testContextMissingTargetFailsInsteadOfOpeningWrongArchivedMessage() async throws {
        let api = try await api(),source = try archive();ArchiveProtocol.posts = [ArchiveProtocol.post(10)]
        do { _ = try await api.archiveContext(source,postID:20);XCTFail("Wrong context accepted") } catch { }
    }
    func testArchiveBroadcastClearsOldLiveRowsAndRetainsComposerDraft() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false),source = try archive()
        model.connected = true;model.liveStatus = .live;model.channels = [source.props.channel];model.selection = 4;model.draft = "Keep unsent draft"
        defer { model.signOutLocally() }
        let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:ArchiveProtocol.post(20)))
        model.posts = [post];XCTAssertTrue(model.canAct(on:post));ArchiveProtocol.posts = []
        model.handleLiveEvent(.init(name:"client.broadcast",payload:.object(["type":.string("channel.archive"),"data":.object(["channel_id":.integer(4)])])))
        XCTAssertTrue(model.posts.isEmpty);XCTAssertEqual(model.draft,"Keep unsent draft");XCTAssertEqual(model.selection,4);XCTAssertFalse(model.canAct(on:post))
        await model.historyTask?.value;XCTAssertTrue(model.posts.isEmpty)
    }
    func testOtherChannelArchiveDoesNotClearSelectedTimeline() async throws {
        let api = try await api(),model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false),source = try archive()
        model.connected = true;model.liveStatus = .live;model.channels = [source.props.channel];model.selection = 4
        defer { model.signOutLocally() }
        let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:ArchiveProtocol.post(20)));model.posts = [post]
        model.handleLiveEvent(.init(name:"client.channel.archive",payload:.object(["channel_id":.integer(99)])))
        XCTAssertEqual(model.posts.map(\.id),[20]);XCTAssertTrue(model.canAct(on:post))
    }
    func testDuplicateArchiveNamesAndIDsRejected() async throws {
        let api = try await api();ArchiveProtocol.names = ["x","x"]
        do { _ = try await api.archiveNames(kind:.anonymous);XCTFail("Duplicate name") } catch { }
        ArchiveProtocol.records = [ArchiveProtocol.record,ArchiveProtocol.record]
        do { _ = try await api.archives(kind:.private,name:"x");XCTFail("Duplicate archive ID") } catch { }
    }
    func testModelArchiveDeletionPreservesLiveDraftSelectionAndTimeline() async throws {
        let api = try await api(), model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false), source = try archive()
        model.connected = true; model.liveStatus = .live; model.selection = 93; model.draft = "Unsent live draft"
        model.archiveDeletions.activate(scope: String(repeating: "a", count: 64), ownerID: 10)
        defer { model.signOutLocally() }
        let preparation = try await model.prepareArchiveDeletion(source, kind: .private, name: "x")
        try await model.deleteArchive(preparation)
        XCTAssertEqual(ArchiveProtocol.calls.filter { $0["method"] == "delete" }.count, 1)
        XCTAssertEqual(model.selection, 93); XCTAssertEqual(model.draft, "Unsent live draft")
        XCTAssertTrue(model.posts.isEmpty); XCTAssertTrue(model.archiveDeletions.pending.isEmpty)
        XCTAssertEqual(ArchiveProtocol.calls.last?["method"], "list")
    }
    func testModelSignOutInvalidatesReviewedArchiveDeletionBeforeNetwork() async throws {
        let api = try await api(), model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false), source = try archive()
        model.connected = true
        model.archiveDeletions.activate(scope: String(repeating: "a", count: 64), ownerID: 10)
        let preparation = try await model.prepareArchiveDeletion(source, kind: .private, name: "x")
        let before = ArchiveProtocol.calls.count
        model.signOutLocally()
        do { try await model.deleteArchive(preparation); XCTFail("Retired account dispatched") } catch { }
        XCTAssertEqual(ArchiveProtocol.calls.count, before)
        XCTAssertTrue(model.archiveDeletions.pending.isEmpty)
    }
    func testModelAccountRetirementDuringFreshArchiveReadCannotDelete() async throws {
        let api = try await api(), model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false), source = try archive()
        model.connected = true
        model.archiveDeletions.activate(scope: String(repeating: "a", count: 64), ownerID: 10)
        let preparation = try await model.prepareArchiveDeletion(source, kind: .private, name: "x")
        ArchiveProtocol.observer = { _ in model.signOutLocally() }
        do { try await model.deleteArchive(preparation); XCTFail("Retired account dispatched") }
        catch is CancellationError { } catch { XCTFail("Expected account retirement cancellation") }
        XCTAssertFalse(ArchiveProtocol.calls.contains { $0["method"] == "delete" })
        XCTAssertTrue(model.archiveDeletions.pending.isEmpty)
    }
}
private final class ArchiveProtocol:URLProtocol {
    static let record:[String:Any] = ["archive_id":6,"post_start":1000,"post_end":2000,"post_id_start":0,"post_id_end":30,"props":["reason":"channel_closed","trigger_user_id":10,"channel":["channel_id":4,"name":"Old channel","purpose":"","type":"private","encrypted":false,"unread":0]]]
    static func post(_ id:Int64)->[String:Any] { ["post_id":id,"channel_id":4,"creator_id":10,"message":"Archived synthetic message","type":"text","create_at":1500] }
    static var names = ["Literal <archive> & name"],records = [record],posts = [post(10),post(20),post(30)]
    static var failSearch = false
    static var countResponse: (([String: String]) -> [String: Any])?
    static var searchTotal:Int?
    static var searchPosts = [post(10),post(20),post(30)]
    static var calls:[[String:String]] = []
    static var observer:((String)->Void)?
    static func reset() { names = ["Literal <archive> & name"];records = [record];posts = [post(10),post(20),post(30)];searchPosts = [post(10),post(20),post(30)];calls = [];observer = nil;countResponse = nil;searchTotal = nil;failSearch = false }
    override class func canInit(with request:URLRequest)->Bool { true }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        if request.url!.path.contains("SYNO.API.Info") { finish(["success":true,"data":Dictionary(uniqueKeysWithValues:["SYNO.Chat.Archive","SYNO.Chat.Post"].map { ($0,["path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"] as [String:Any]) })]);return }
        var data = request.httpBody ?? Data()
        if data.isEmpty,let stream = request.httpBodyStream { stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:2048);while stream.hasBytesAvailable { let n = stream.read(&buffer,maxLength:buffer.count);if n <= 0 { break };data.append(contentsOf:buffer.prefix(n)) } }
        var parts = URLComponents();parts.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        var fields = Dictionary((parts.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last });fields["api"] = request.url!.lastPathComponent;Self.calls.append(fields)
        if fields["api"] == "SYNO.Chat.Archive", fields["method"] == "delete" {
            guard fields["archive_id"] == "6" else { finish(["success":false,"error":["code":404]]);return }
            Self.records = [];finish(["success":true]);return
        }
        let result:[String:Any]
        if fields["api"] == "SYNO.Chat.Post" {
            if fields["method"] == "search" && Self.failSearch { finish(["success":false,"error":["code":117]]);return }
            if fields["method"] == "search", fields["limit"] == "1", let countResponse = Self.countResponse { result = countResponse(fields) }
            else if fields["method"] == "search" { result = ["search_results":Self.searchPosts,"total":Self.searchTotal ?? Self.searchPosts.count] }
            else if fields["prev_count"] == "0" && fields["next_count"] == "0" { result = ["posts":[Self.post(10)]] }
            else { result = ["posts":Self.posts] }
        } else { result = fields["method"] == "list_name" ? ["channel_names":Self.names] : ["archives":Self.records] }
        if let observer = Self.observer { DispatchQueue.main.async { observer(fields["api"] ?? "");self.finish(["success":true,"data":result]) } } else { finish(["success":true,"data":result]) }
    }
    func finish(_ object:[String:Any]) { let data = try! JSONSerialization.data(withJSONObject:object);client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self) }
    override func stopLoading() { }
}
