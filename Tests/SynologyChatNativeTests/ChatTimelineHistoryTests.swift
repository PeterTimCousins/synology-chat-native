import XCTest
@testable import SynologyChatNative

@MainActor final class ChatTimelineHistoryTests:XCTestCase {
    private func row(_ id:Int64,channel:Int64 = 93,message:String = "Synthetic",updated:Int64 = 0) -> [String:Any] {
        ["post_id":id,"channel_id":channel,"creator_id":10,"message":message,"type":"normal","thread_id":0,"create_at":id,"update_at":updated]
    }
    private func page(_ ids:[Int64],channel:Int64 = 93) -> Data { response(ids.map { row($0,channel:channel) }) }
    private func response(_ rows:[[String:Any]]) -> Data { try! JSONSerialization.data(withJSONObject:["success":true,"data":["posts":rows]]) }
    private func model() async throws -> NativeChatPreviewModel {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [TimelineHistoryProtocol.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://synthetic.test")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:config))
        try await api.discover()
        let model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false)
        model.channels = try [93,94].map { id in
            try JSONDecoder().decode(ChatChannel.self,from:Data("{\"channel_id\":\(id),\"name\":\"Synthetic\",\"type\":\"anonymous\",\"encrypted\":false,\"unread\":0}".utf8))
        }
        model.selection = 93;model.connected = true;model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally();TimelineHistoryProtocol.route = nil }
        return model
    }
    private func openContext(_ model:NativeChatPreviewModel,anchor:Int64 = 100,ids:[Int64]) async {
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.page(ids)) }
        model.navigateToMessage(channelID:93,postID:anchor);await model.historyTask?.value
    }
    func testJumpHighlightBelongsToExactMessageAndReader() async throws {
        let model = try await model()
        await openContext(model, ids: [99, 100, 101])
        let target = try XCTUnwrap(model.posts.first { $0.id == 100 })
        let neighbour = try XCTUnwrap(model.posts.first { $0.id == 99 })
        let firstJump = try XCTUnwrap(model.jumpHighlightStart(for: target, inThread: false))
        var deleted = row(100)
        deleted["delete_at"] = 1
        let tombstone = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: deleted))
        XCTAssertNil(model.jumpHighlightStart(for: tombstone, inThread: false))
        XCTAssertNil(model.jumpHighlightStart(for: neighbour, inThread: false))
        XCTAssertNil(model.jumpHighlightStart(for: target, inThread: true))
        model.refreshMessages()
        await model.historyTask?.value
        XCTAssertEqual(model.jumpHighlightStart(for: target, inThread: false), firstJump)
        await openContext(model, ids: [99, 100, 101])
        XCTAssertGreaterThan(try XCTUnwrap(model.jumpHighlightStart(for: target, inThread: false)), firstJump)
        model.loadSelection(returningToLatest: true)
        await model.historyTask?.value
        XCTAssertNil(model.jumpHighlightStart(for: target, inThread: false))
    }

    func testMissingRootKeepsAdjacentMessagesAndDoesNotOpenAnotherThread() async throws {
        let model = try await model()
        model.draft = "Unsent draft"
        var reads: [[String: String]] = []
        TimelineHistoryProtocol.route = { request, fields in
            reads.append(fields)
            request.respond(self.page(fields["prev_count"] == "0" ? [] : [99, 101]))
        }
        model.navigateToMessage(channelID: 93, postID: 111, threadID: 100)
        await model.historyTask?.value

        XCTAssertEqual(model.posts.map(\.id), [99, 101])
        XCTAssertEqual(model.scrollPostID, 99)
        for neighbour in model.posts { XCTAssertNil(model.jumpHighlightStart(for: neighbour, inThread: false)) }
        XCTAssertNil(model.threadRoot)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.canRetryMessageContext)
        XCTAssertTrue(model.messageContextUnavailable)
        XCTAssertTrue(model.viewingMessageContext)
        XCTAssertEqual(model.draft, "Unsent draft")
        XCTAssertEqual(reads.map { $0["post_id"] }, ["100", "100"])
    }

    func testInvalidExactRootKeepsNeighborsUntilOriginalReplyCanBeOpened() async throws {
        let model = try await model()
        let foreign = row(100, channel: 94)
        var nested = row(100)
        nested["thread_id"] = 60
        for invalid in [foreign, nested] {
            TimelineHistoryProtocol.route = { request, fields in
                request.respond(fields["prev_count"] == "0" ? self.response([invalid]) : self.page([101, 102]))
            }
            model.navigateToMessage(channelID: 93, postID: 111, threadID: 100)
            await model.historyTask?.value
            XCTAssertEqual(model.posts.map(\.id), [101, 102])
            XCTAssertEqual(model.scrollPostID, 101)
            XCTAssertTrue(model.canRetryMessageContext)
            XCTAssertFalse(model.messageContextUnavailable)
            XCTAssertNil(model.threadRoot)
        }
        let reader = model.historyViewportToken
        TimelineHistoryProtocol.route = { request, _ in
            request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
        }
        model.retryMessageContext(reader: reader)
        await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), [101, 102])
        XCTAssertEqual(model.historyViewportToken, reader)
        XCTAssertTrue(model.canRetryMessageContext)

        var reads: [[String: String]] = []
        TimelineHistoryProtocol.route = { request, fields in
            reads.append(fields)
            if fields["thread_id"] == "100" {
                var reply = self.row(111)
                reply["thread_id"] = 100
                request.respond(self.response([reply]))
            } else { request.respond(self.page(fields["prev_count"] == "0" ? [100] : [101, 102])) }
        }
        model.retryMessageContext(reader: reader)
        await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), [100, 101, 102])
        XCTAssertEqual(model.threadRoot?.id, 100)
        XCTAssertEqual(model.nativeThreadScrollPostID, 111)
        let reply = try XCTUnwrap(model.replies.first { $0.id == 111 })
        XCTAssertNotNil(model.jumpHighlightStart(for: reply, inThread: true))
        XCTAssertNil(model.jumpHighlightStart(for: reply, inThread: false))
        let parent = try XCTUnwrap(model.threadRoot)
        XCTAssertNil(model.jumpHighlightStart(for: parent, inThread: false))
        XCTAssertNil(model.jumpHighlightStart(for: parent, inThread: true))
        XCTAssertEqual(reads.map { $0["post_id"] }, ["100", "111"])
        XCTAssertEqual(reads.first?["prev_count"], "0")
        XCTAssertFalse(model.canRetryMessageContext)
        XCTAssertFalse(model.messageContextUnavailable)
    }

    func testEmptyUnavailableContextRemainsScopedAcrossRefreshAndCanReturnToLatest() async throws {
        let model = try await model()
        var reads: [String?] = []
        TimelineHistoryProtocol.route = { request, fields in
            reads.append(fields["post_id"])
            request.respond(self.page(fields["post_id"] == nil ? [200] : []))
        }
        model.navigateToMessage(channelID: 93, postID: 100)
        await model.historyTask?.value
        let reader = model.historyViewportToken
        XCTAssertFalse(model.canLoadNewer)
        XCTAssertNil(model.scrollPostID)
        XCTAssertTrue(model.messageContextUnavailable)
        model.refreshMessages()
        await model.historyTask?.value
        XCTAssertEqual(model.historyViewportToken, reader)
        XCTAssertTrue(model.messageContextUnavailable)
        XCTAssertEqual(model.posts.count, 0)
        model.loadSelection(returningToLatest: true)
        await model.historyTask?.value
        XCTAssertEqual(reads, ["100", "100", "100", nil])
        XCTAssertEqual(model.posts.map(\.id), [200])
        XCTAssertFalse(model.messageContextUnavailable)
        XCTAssertFalse(model.viewingMessageContext)
    }

    func testRetryMainSourceRetainsPagedMessagesAndExhaustedBoundaries() async throws {
        let model = try await model()
        model.draft = "Unsent main draft"
        TimelineHistoryProtocol.route = { request, fields in
            if fields["prev_count"] == "0" {
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
            } else {
                request.respond(self.page(Array(85...99) + [101]))
            }
        }
        model.navigateToMessage(channelID: 93, postID: 100)
        await model.historyTask?.value
        let reader = model.historyViewportToken
        XCTAssertTrue(model.canRetryMessageContext)
        TimelineHistoryProtocol.route = { request, fields in
            request.respond(self.page(fields["post_id"] == "85" ? [84, 85] : [101, 102]))
        }
        await model.loadOlder()
        await model.loadNewer()
        XCTAssertFalse(model.canLoadOlder)
        XCTAssertFalse(model.canLoadNewer)
        var reads: [[String: String]] = []
        TimelineHistoryProtocol.route = { request, fields in
            reads.append(fields)
            request.respond(self.page(fields["prev_count"] == "0" ? [100] : Array(85...99) + [101]))
        }
        model.retryMessageContext(reader: reader)
        await model.historyTask?.value
        XCTAssertEqual(reads.map { $0["prev_count"] }, ["0"])
        XCTAssertEqual(reads.first?["next_count"], "0")
        XCTAssertEqual(model.posts.map(\.id), Array(84...102))
        XCTAssertEqual(model.scrollPostID, 100)
        XCTAssertFalse(model.canLoadOlder)
        XCTAssertFalse(model.canLoadNewer)
        XCTAssertEqual(model.historyViewportToken, reader)
        XCTAssertEqual(model.draft, "Unsent main draft")
    }

    func testUnavailableMainSourceScrollsOnlyToASurvivingMessage() async throws {
        let model = try await model()
        var gone = row(99)
        gone["delete_at"] = 120
        for (neighbors, expected): ([[String: Any]], Int64?) in [
            ([row(98), gone, row(101)], 98), ([gone, row(101)], 101), ([gone], nil)
        ] {
            TimelineHistoryProtocol.route = { request, fields in
                request.respond(self.response(fields["prev_count"] == "0" ? [] : neighbors))
            }
            model.navigateToMessage(channelID: 93, postID: 100)
            await model.historyTask?.value
            XCTAssertTrue(model.messageContextUnavailable)
            XCTAssertEqual(model.posts.count, neighbors.count)
            XCTAssertEqual(model.scrollPostID, expected)
        }
    }

    func testEmptyMainContextCanRecoverItsFirstPostAndLoadNewerMessages() async throws {
        let model = try await model()
        TimelineHistoryProtocol.route = { request, fields in
            if fields["prev_count"] == "0" {
                request.client?.urlProtocol(request, didFailWithError: URLError(.timedOut))
            } else { request.respond(self.page([])) }
        }
        model.navigateToMessage(channelID: 93, postID: 100)
        await model.historyTask?.value
        XCTAssertFalse(model.canLoadNewer)
        var reads: [[String: String]] = []
        TimelineHistoryProtocol.route = { request, fields in
            reads.append(fields)
            request.respond(self.page(fields["next_count"] == "30" ? [100, 101] : [100]))
        }
        model.retryMessageContext(reader: model.historyViewportToken)
        await model.historyTask?.value
        XCTAssertTrue(model.canLoadNewer)
        await model.loadNewer()
        XCTAssertEqual(reads.map { $0["next_count"] }, ["0", "30"])
        XCTAssertEqual(model.posts.map(\.id), [100, 101])
        XCTAssertFalse(model.canLoadNewer)
    }

    func testRetryWaitsForAdjacentThreadToCloseAndRejectedReadRetiresItsContext() async throws {
        let model = try await model()
        TimelineHistoryProtocol.route = { request, fields in
            if fields["thread_id"] != nil { request.respond(self.page([])) }
            else if fields["prev_count"] == "0" {
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
            } else { request.respond(self.page([99, 101])) }
        }
        model.navigateToMessage(channelID: 93, postID: 100)
        await model.historyTask?.value
        let reader = model.historyViewportToken
        let neighbor = try XCTUnwrap(model.posts.first)
        await model.openThread(neighbor)
        XCTAssertFalse(model.canRetryMessageContext)
        model.retryMessageContext(reader: reader)
        XCTAssertEqual(model.threadRoot?.id, 99)
        model.dismissThread()
        XCTAssertTrue(model.canRetryMessageContext)
        var counts: [String?] = []
        TimelineHistoryProtocol.route = { request, fields in
            counts.append(fields["prev_count"])
            request.respond(Data(#"{"success":false,"error":{"code":105}}"#.utf8))
        }
        model.retryMessageContext(reader: reader)
        await model.historyTask?.value
        XCTAssertEqual(counts, ["0"])
        XCTAssertTrue(model.posts.isEmpty)
        XCTAssertNotEqual(model.historyViewportToken, reader)
        XCTAssertNotNil(model.error)
        TimelineHistoryProtocol.route = { request, fields in
            counts.append(fields["prev_count"])
            request.respond(self.page([100]))
        }
        model.retryMessageContext(reader: model.historyViewportToken)
        await model.historyTask?.value
        XCTAssertEqual(counts, ["0", "15"])
        XCTAssertEqual(model.scrollPostID, 100)
    }

    func testRetryKeepsAnEditorOpenedOnAnAdjacentMessage() async throws {
        let model = try await model()
        TimelineHistoryProtocol.route = { request, fields in
            if fields["prev_count"] == "0" {
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
            } else { request.respond(self.page([99, 101])) }
        }
        model.navigateToMessage(channelID: 93, postID: 100)
        await model.historyTask?.value
        let reader = model.historyViewportToken
        let neighbor = try XCTUnwrap(model.posts.first)
        let started = expectation(description: "Retry started")
        var held: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, _ in held = request; started.fulfill() }
        model.retryMessageContext(reader: reader)
        await fulfillment(of: [started], timeout: 2)
        let editor = UUID()
        model.beginMessageEditing(owner: editor, post: neighbor)
        held?.respond(page([100]))
        await model.historyTask?.value
        XCTAssertEqual(model.activeMessageEditor, editor)
        XCTAssertEqual(model.posts.map(\.id), [99, 101])
        XCTAssertEqual(model.scrollPostID, 99)
        XCTAssertFalse(model.canRetryMessageContext)
        model.endMessageEditing(owner: editor)
        XCTAssertTrue(model.canRetryMessageContext)
    }

    func testDeletionWinsOverAnInFlightExactMainLookup() async throws {
        let model = try await model()
        let started = expectation(description: "Exact root lookup")
        var exact: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, fields in
            if fields["prev_count"] == "0" { exact = request; started.fulfill() }
            else { request.respond(self.page([99, 101])) }
        }
        model.navigateToMessage(channelID: 93, postID: 111, threadID: 100)
        await fulfillment(of: [started], timeout: 2)
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(93), "post_id": .integer(100)])))
        exact?.respond(page([100]))
        await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id), [99, 101])
        XCTAssertEqual(model.scrollPostID, 99)
        XCTAssertTrue(model.messageContextUnavailable)
        XCTAssertFalse(model.canRetryMessageContext)
        XCTAssertNil(model.threadRoot)
    }

    func testFirstAppearanceAfterNotificationSelectedChannelOpensExactReplyOnce() async throws {
        let model = try await model()
        model.selection = nil
        let scope = String(repeating: "a", count: 64)
        model.notificationRouting.activate(scope: scope)
        var requests: [String] = []
        TimelineHistoryProtocol.route = { request, fields in
            requests.append(fields["post_id"] ?? "latest")
            if fields["thread_id"] == "100" {
                var reply = self.row(111)
                reply["thread_id"] = 100
                request.respond(self.response([reply]))
            } else { request.respond(self.page([100])) }
        }
        let destination = try XCTUnwrap(ChatNotificationDestination(userInfo: [
            "nativeAccountScope": scope, "nativeChannelID": "93", "nativePostID": "111", "nativeThreadID": "100"
        ]))
        model.receiveNotification(destination)
        XCTAssertEqual(model.selection, 93)
        model.loadPendingLocationOnAppearance()
        model.loadPendingLocationOnAppearance()
        await model.historyTask?.value
        model.loadPendingLocationOnAppearance()
        XCTAssertEqual(requests, ["100", "111"])
        XCTAssertEqual(model.nativeThreadScrollPostID, 111)
        XCTAssertEqual(model.threadRoot?.id, 100)
    }

    func testRefreshAfterInterruptedNotificationOpensOriginalThreadReply() async throws {
        let model = try await model()
        let scope = String(repeating: "a", count: 64)
        let destination = try XCTUnwrap(ChatNotificationDestination(userInfo: [
            "nativeAccountScope": scope, "nativeChannelID": "93", "nativePostID": "111", "nativeThreadID": "100"
        ]))
        model.draft = "Unsent conversation draft"
        model.threadDrafts[100] = "Unsent reply draft"
        model.liveStatus = .connecting
        model.receiveNotification(destination)
        model.notificationRouting.activate(scope: scope)
        model.liveStatus = .live
        TimelineHistoryProtocol.route = { request, _ in
            request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
        }
        XCTAssertTrue(model.openPendingNotification())
        await model.historyTask?.value
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.canRetryMessageContext)
        XCTAssertFalse(model.openPendingNotification())

        var reads: [[String: String]] = []
        TimelineHistoryProtocol.route = { request, parameters in
            reads.append(parameters)
            if parameters["thread_id"] == "100" {
                var reply = self.row(111)
                reply["thread_id"] = 100
                request.respond(self.response([reply]))
            } else if parameters["post_id"] == "100" {
                request.respond(self.page([99, 100, 101]))
            } else { request.respond(self.page([190, 191])) }
        }
        model.refreshMessages()
        await model.historyTask?.value
        XCTAssertEqual(reads.first?["post_id"], "100")
        XCTAssertEqual(model.scrollPostID, 100)
        XCTAssertEqual(model.threadRoot?.id, 100)
        XCTAssertEqual(model.nativeThreadScrollPostID, 111)
        XCTAssertEqual(model.replies.map(\.id), [111])
        XCTAssertEqual(model.draft, "Unsent conversation draft")
        XCTAssertEqual(model.replyDraft, "Unsent reply draft")
        XCTAssertFalse(model.canRetryMessageContext)
    }

    func testNewContextAndBackToLatestSupersedeInterruptedNotification() async throws {
        let model = try await model()
        TimelineHistoryProtocol.route = { request, _ in
            request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
        }
        model.navigateToMessage(channelID: 93, postID: 100)
        await model.historyTask?.value
        let firstReader = model.historyViewportToken
        model.navigateToMessage(channelID: 93, postID: 200)
        await model.historyTask?.value
        let secondReader = model.historyViewportToken
        XCTAssertNotEqual(firstReader, secondReader)
        XCTAssertTrue(model.canRetryMessageContext)
        var reads: [String?] = []
        TimelineHistoryProtocol.route = { request, parameters in
            reads.append(parameters["post_id"])
            request.respond(self.page([290, 291]))
        }
        model.retryMessageContext(reader: firstReader)
        XCTAssertEqual(model.historyViewportToken, secondReader)
        XCTAssertTrue(model.canRetryMessageContext)
        model.loadSelection(returningToLatest: true)
        await model.historyTask?.value
        model.retryMessageContext(reader: secondReader)
        XCTAssertFalse(model.canRetryMessageContext)
        XCTAssertFalse(model.viewingMessageContext)
        XCTAssertEqual(model.posts.map(\.id), [290, 291])
        XCTAssertEqual(reads, [nil])
    }

    func testReconnectReplacesInFlightContextReadWithSameTarget() async throws {
        let model = try await model()
        let started = expectation(description: "Initial context request")
        TimelineHistoryProtocol.route = { _, _ in started.fulfill() }
        model.navigateToMessage(channelID: 93, postID: 100)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertFalse(model.canRetryMessageContext)
        var reads: [String?] = []
        TimelineHistoryProtocol.route = { request, parameters in
            reads.append(parameters["post_id"])
            request.respond(self.page([99, 100, 101]))
        }
        model.loadSelection(preservingThread: true, preservingViewport: true)
        await model.historyTask?.value
        XCTAssertEqual(reads, ["100"])
        XCTAssertEqual(model.scrollPostID, 100)
        XCTAssertTrue(model.viewingMessageContext)
        XCTAssertFalse(model.canRetryMessageContext)
    }

    func testRecentContextUsesStrictPrecedingCountAndOlderPageIgnoresInclusiveBoundary() async throws {
        let model = try await model();await openContext(model,ids:Array(85...100))
        XCTAssertTrue(model.canLoadOlder,"Fifteen preceding posts are a full older context side even with no following posts")
        XCTAssertTrue(model.canLoadNewer,"Context alone cannot establish the current latest boundary")
        var fields:[String:String] = [:]
        TimelineHistoryProtocol.route = { request,parameters in fields = parameters;request.respond(self.page(Array(55...85))) }
        await model.loadOlder()
        XCTAssertEqual(fields["post_id"],"85");XCTAssertEqual(fields["prev_count"],"30");XCTAssertEqual(fields["next_count"],"0")
        XCTAssertEqual(model.posts.map(\.id),Array(55...100));XCTAssertTrue(model.canLoadOlder)
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.page([54,55])) }
        await model.loadOlder();XCTAssertEqual(model.posts.first?.id,54);XCTAssertFalse(model.canLoadOlder)
    }
    func testNewerPagesUseStrictCursorDeduplicateAndLeaveTheContextAtTheEnd() async throws {
        let model = try await model();await openContext(model,ids:Array(85...100))
        var requests:[[String:String]] = []
        TimelineHistoryProtocol.route = { request,fields in
            requests.append(fields)
            request.respond(self.page(requests.count == 1 ? Array(100...130)+[130] : [130,131]))
        }
        await model.loadNewer()
        XCTAssertEqual(model.posts.map(\.id),Array(85...130));XCTAssertTrue(model.canLoadNewer)
        await model.loadNewer();XCTAssertEqual(model.posts.map(\.id),Array(85...131));XCTAssertFalse(model.canLoadNewer)
        XCTAssertEqual(requests.map{$0["post_id"]},["100","130"])
        XCTAssertTrue(requests.allSatisfy{$0["prev_count"] == "0" && $0["next_count"] == "30" && $0["version"] == "5"})
        XCTAssertFalse(model.viewingMessageContext)
        await model.loadNewer();XCTAssertEqual(requests.count,2)
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.page(Array(102...131))) }
        model.loadSelection();await model.historyTask?.value
        XCTAssertFalse(model.viewingMessageContext);XCTAssertFalse(model.canLoadNewer)
    }
    func testForwardControlChecksItsOwnBoundaryAndKeepsManualPagingAfterUncertainReads() async throws {
        let model = try await model()
        await openContext(model, ids: [99, 100])
        let reader = model.historyViewportToken
        model.draft = "Unsent"
        var reads = 0
        TimelineHistoryProtocol.route = { request, fields in
            reads += 1
            XCTAssertEqual(fields["post_id"], "100")
            XCTAssertEqual(fields["prev_count"], "0")
            XCTAssertEqual(fields["next_count"], "1")
            switch reads {
            case 1: request.respond(self.page([100, 101]))
            case 2: request.respond(self.page([100], channel: 94))
            case 3: request.client?.urlProtocol(request, didFailWithError: URLError(.timedOut))
            default: request.respond(self.page([100]))
            }
        }
        await model.checkNewerMessages(reader: UUID(), after: 100)
        await model.checkNewerMessages(reader: reader, after: 99)
        XCTAssertEqual(reads, 0)
        for _ in 0..<3 {
            await model.checkNewerMessages(reader: reader, after: 100)
            XCTAssertTrue(model.canLoadNewer)
        }
        await model.checkNewerMessages(reader: reader, after: 100)
        XCTAssertFalse(model.canLoadNewer)
        XCTAssertEqual(model.posts.map(\.id), [99, 100])
        XCTAssertEqual(model.draft, "Unsent")
        XCTAssertFalse(model.viewingMessageContext, "The end of the conversation is confirmed")
        XCTAssertNil(model.error)
    }

    func testAMainPostArrivingWhileAContextLoadsForwardIsNotLost() async throws {
        let model = try await model()
        await openContext(model, ids: [99, 100])
        let reader = model.historyViewportToken
        let began = expectation(description: "Forward page held")
        var held: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, fields in
            if fields["next_count"] == "30" { held = request; began.fulfill() }
            else if let id = fields["post_id"].flatMap(Int64.init) { request.respond(self.page([id])) }
            else { request.respond(self.page([])) }
        }
        func receive(_ id: Int64) async {
            model.handleLiveEvent(.init(name: "client.post.create", payload: .object(["channel_id": .integer(93), "post_id": .integer(id)])))
            for task in Array(model.eventTasks.values) { await task.value }
        }
        await receive(101)
        XCTAssertTrue(model.canLoadNewer)
        XCTAssertEqual(model.posts.map(\.id), [99, 100])
        let loading = Task { await model.loadNewer() }
        await fulfillment(of: [began], timeout: 2)
        await receive(102)
        held?.respond(page([100, 101]))
        await loading.value
        XCTAssertTrue(model.canLoadNewer)
        XCTAssertEqual(model.posts.map(\.id), [99, 100, 101])
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.page([101, 102])) }
        await model.loadNewer()
        XCTAssertFalse(model.canLoadNewer)
        XCTAssertEqual(model.posts.map(\.id), [99, 100, 101, 102])
        XCTAssertEqual(model.historyViewportToken, reader)
    }

    func testBoundaryOnlyNewerPageExhaustsWithoutRepeatingOrDroppingPosts() async throws {
        let model = try await model();await openContext(model,ids:[99,100])
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.page([100,100])) }
        await model.loadNewer()
        XCTAssertEqual(model.posts.map(\.id),[99,100]);XCTAssertFalse(model.canLoadNewer);XCTAssertFalse(model.viewingMessageContext)
    }
    func testExplicitBackToLatestPublishesBottomIntentWithoutPinningFutureScrollToAnOldPost() async throws {
        let model = try await model();await openContext(model,ids:Array(85...115))
        model.draft = "Unsent exact latest-return draft 😀"
        let initial = model.latestHistoryScrollRevision
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.page(Array(130...159))) }
        model.loadSelection(returningToLatest:true);await model.historyTask?.value
        XCTAssertNotEqual(model.latestHistoryScrollRevision,initial)
        XCTAssertFalse(model.viewingMessageContext);XCTAssertNil(model.scrollPostID)
        XCTAssertEqual(model.posts.last?.id,159);XCTAssertEqual(model.draft,"Unsent exact latest-return draft 😀")
        let explicit = model.latestHistoryScrollRevision
        model.loadSelection();await model.historyTask?.value
        XCTAssertEqual(model.latestHistoryScrollRevision,explicit,"A background refresh must not manufacture another explicit latest jump")
    }
    func testFailedReturnToLatestKeepsOwnedContextUntilSuccessfulRetry() async throws {
        let model = try await model()
        await openContext(model, ids: Array(85...115))
        let token = model.historyViewportToken
        let revision = model.latestHistoryScrollRevision
        model.draft = "Unsent while reconnecting"
        TimelineHistoryProtocol.route = { request, _ in
            request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
        }
        model.loadSelection(returningToLatest: true)
        XCTAssertEqual(model.posts.map(\.id), Array(85...115))
        await model.historyTask?.value
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.historyViewportToken, token)
        XCTAssertEqual(model.latestHistoryScrollRevision, revision)
        XCTAssertTrue(model.viewingMessageContext)
        XCTAssertTrue(model.canLoadNewer)
        XCTAssertEqual(model.scrollPostID, 100)
        XCTAssertEqual(model.posts.map(\.id), Array(85...115))

        TimelineHistoryProtocol.route = { request, _ in request.respond(self.page(Array(150...179))) }
        model.loadSelection(returningToLatest: true)
        await model.historyTask?.value
        XCTAssertNil(model.error)
        XCTAssertNotEqual(model.historyViewportToken, token)
        XCTAssertNotEqual(model.latestHistoryScrollRevision, revision)
        XCTAssertFalse(model.viewingMessageContext)
        XCTAssertFalse(model.canLoadNewer)
        XCTAssertEqual(model.posts.map(\.id), Array(150...179))
        XCTAssertEqual(model.draft, "Unsent while reconnecting")
    }

    func testRejectedLatestReadClearsThePreviousPage() async throws {
        let model = try await model()
        await openContext(model, ids: Array(85...115))
        let token = model.historyViewportToken
        TimelineHistoryProtocol.route = { request, _ in
            request.respond(Data(#"{"success":false,"error":{"code":105}}"#.utf8))
        }
        model.loadSelection(returningToLatest: true)
        await model.historyTask?.value
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.posts.isEmpty)
        XCTAssertNotEqual(model.historyViewportToken, token)
        XCTAssertFalse(model.viewingMessageContext)
        XCTAssertFalse(model.canLoadNewer)
    }

    func testChannelRemovalDuringLatestReadImmediatelyDiscardsHistory() async throws {
        let model = try await model()
        await openContext(model, ids: Array(85...115))
        let started = expectation(description: "Latest page read started")
        var held: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, _ in
            held = request
            started.fulfill()
        }
        model.loadSelection(returningToLatest: true)
        await fulfillment(of: [started], timeout: 2)
        let channels = model.channels
        model.channels.removeAll { $0.id == 93 }
        XCTAssertTrue(model.posts.isEmpty)
        model.channels = channels
        XCTAssertNotNil(held)
        await model.historyTask?.value
        XCTAssertTrue(model.posts.isEmpty)
    }

    func testEditorOpenedWhileReturningToLatestKeepsItsOriginalPage() async throws {
        let model = try await model()
        await openContext(model, ids: Array(85...115))
        let token = model.historyViewportToken
        let revision = model.latestHistoryScrollRevision
        let owner = UUID()
        let start = expectation(description: "Latest page read started")
        var held: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, _ in
            held = request
            start.fulfill()
        }
        model.loadSelection(returningToLatest: true)
        await fulfillment(of: [start], timeout: 2)
        let post = try XCTUnwrap(model.posts.first)
        model.beginMessageEditing(owner: owner, post: post)
        held?.respond(page(Array(150...179)))
        await model.historyTask?.value
        XCTAssertEqual(model.historyViewportToken, token)
        XCTAssertEqual(model.latestHistoryScrollRevision, revision)
        XCTAssertEqual(model.activeMessageEditor, owner)
        XCTAssertEqual(model.posts.first?.id, post.id)
        XCTAssertTrue(model.viewingMessageContext)
        XCTAssertFalse(model.loadingHistory)
    }

    func testReconnectRetainsReaderTicketAndInputWithoutPublishingNavigation() async throws {
        let model = try await model();await openContext(model,ids:Array(85...115))
        model.draft = "Unsent exact Unicode 😀"
        let oldToken = model.historyViewportToken
        let oldNavigation = model.scrollPostID,oldLatestIntent = model.latestHistoryScrollRevision
        model.noteTimelineViewport(postID:92,atBottom:false,token:oldToken,account:model.accountGeneration,channelID:93)
        var anchor:String?
        TimelineHistoryProtocol.route = { request,fields in
            anchor = fields["post_id"]
            let center = Int64(anchor ?? "") ?? 92
            request.respond(self.page(Array((center-15)...(center+15))))
        }
        model.loadSelection(preservingThread:true,preservingViewport:true)
        model.noteTimelineViewport(postID:107,atBottom:false,token:UUID(),account:model.accountGeneration,channelID:93)
        model.noteTimelineViewport(postID:100,atBottom:false,token:oldToken,account:model.accountGeneration,channelID:93)
        await model.historyTask?.value
        XCTAssertEqual(anchor,"92");XCTAssertEqual(model.scrollPostID,oldNavigation);XCTAssertEqual(model.latestHistoryScrollRevision,oldLatestIntent)
        XCTAssertEqual(model.historyViewportToken,oldToken);XCTAssertTrue(model.viewingMessageContext)
        XCTAssertEqual(model.draft,"Unsent exact Unicode 😀")
        model.loadSelection(preservingThread:true,preservingViewport:true);await model.historyTask?.value
        XCTAssertEqual(anchor,"100","The retained reader accepts input made while the previous read was pending; a foreign ticket is rejected")
        XCTAssertNil(model.error)
    }

    func testRefreshRecognizesDeletedMainSourceWithoutMovingTheReader() async throws {
        let model = try await model()
        await openContext(model, ids: [99, 100, 101])
        model.draft = "Keep my conversation draft"
        let token = model.historyViewportToken, revision = model.historyScrollRevision
        model.noteTimelineViewport(postID: 101, atBottom: false, token: token, account: model.accountGeneration, channelID: 93)
        var deleted = row(100)
        deleted["delete_at"] = 120
        TimelineHistoryProtocol.route = { request, fields in
            XCTAssertEqual(fields["post_id"], "101")
            request.respond(self.response([self.row(99), deleted, self.row(101)]))
        }
        model.refreshMessages()
        await model.historyTask?.value
        XCTAssertTrue(model.messageContextUnavailable)
        XCTAssertFalse(model.canRetryMessageContext)
        XCTAssertEqual(model.historyViewportToken, token)
        XCTAssertEqual(model.historyScrollRevision, revision)
        XCTAssertEqual(model.draft, "Keep my conversation draft")
    }

    func testRootDeletedWhileOfflineClosesThreadAndRetainsDrafts() async throws {
        for exactReturnsTombstone in [true, false] {
            let model = try await model()
            var reply = row(111)
            reply["thread_id"] = 100
            TimelineHistoryProtocol.route = { request, fields in
                request.respond(fields["thread_id"] == nil ? self.page([99, 100, 101]) : self.response([reply]))
            }
            model.navigateToMessage(channelID: 93, postID: 111, threadID: 100)
            await model.historyTask?.value
            XCTAssertEqual(model.threadRoot?.id, 100)
            model.draft = "Main text"
            model.replyDraft = "Reply text"
            let token = model.historyViewportToken, revision = model.historyScrollRevision
            let threadToken = model.nativeThreadViewportToken
            var reads: [[String: String]] = []
            TimelineHistoryProtocol.route = { request, fields in
                reads.append(fields)
                var deleted = self.row(100)
                deleted["delete_at"] = 120
                if fields["thread_id"] != nil { request.respond(self.response([reply])) }
                else if fields["prev_count"] == "0" { request.respond(self.response(exactReturnsTombstone ? [deleted] : [])) }
                else { request.respond(self.page([99, 101])) }
            }
            model.refreshMessages()
            await model.historyTask?.value
            XCTAssertEqual(reads.map { $0["prev_count"] }, ["15", "0"])
            XCTAssertNil(model.threadRoot)
            XCTAssertTrue(model.replies.isEmpty)
            XCTAssertFalse(model.canComposeInThread)
            XCTAssertNotEqual(model.nativeThreadViewportToken, threadToken)
            XCTAssertTrue(model.messageContextUnavailable)
            XCTAssertFalse(model.canRetryMessageContext)
            XCTAssertNil(model.error)
            XCTAssertEqual(model.historyViewportToken, token)
            XCTAssertEqual(model.historyScrollRevision, revision)
            XCTAssertEqual(model.draft, "Main text")
            XCTAssertEqual(model.threadDrafts[100], "Reply text")
        }
    }

    func testRefreshOfAnExcludedMainSourceDistinguishesAvailableMissingAndInterruptedReads() async throws {
        let model = try await model()
        for outcome in ["available", "missing", "interrupted"] {
            await openContext(model, ids: [99, 100, 101])
            let revision = model.historyScrollRevision
            var reads: [String?] = []
            TimelineHistoryProtocol.route = { request, fields in
                reads.append(fields["prev_count"])
                if fields["prev_count"] == "15" { request.respond(self.page([101])) }
                else if outcome == "interrupted" { request.client?.urlProtocol(request, didFailWithError: URLError(.timedOut)) }
                else { request.respond(self.page(outcome == "available" ? [100] : [])) }
            }
            model.refreshMessages()
            await model.historyTask?.value
            XCTAssertEqual(reads, ["15", "0"])
            XCTAssertEqual(model.posts.contains(where: { $0.id == 100 }), outcome == "available")
            XCTAssertEqual(model.messageContextUnavailable, outcome == "missing")
            XCTAssertEqual(model.canRetryMessageContext, outcome == "interrupted")
            XCTAssertEqual(model.historyScrollRevision, revision)
        }
    }

    func testOpenThreadRefreshRestoresExcludedRootAndRejectsMalformedExactRead() async throws {
        let model = try await model()
        var reply = row(111)
        reply["thread_id"] = 100
        TimelineHistoryProtocol.route = { request, fields in
            request.respond(fields["thread_id"] == nil ? self.page([99, 100, 101]) : self.response([reply]))
        }
        model.navigateToMessage(channelID: 93, postID: 111, threadID: 100)
        await model.historyTask?.value
        let reader = model.nativeThreadViewportToken
        model.replyDraft = "Still writing"
        for wrongChannel in [true, false] {
            var reads: [String?] = []
            TimelineHistoryProtocol.route = { request, fields in
                reads.append(fields["prev_count"])
                if fields["thread_id"] != nil { request.respond(self.response([reply])) }
                else if fields["prev_count"] == "0" {
                    request.respond(self.page([100], channel: wrongChannel ? 94 : 93))
                } else { request.respond(self.page([99, 101])) }
            }
            model.refreshMessages()
            await model.historyTask?.value
            // The reply is the thread's newest, so its refresh reads the latest page.
            XCTAssertEqual(reads, wrongChannel ? ["15", "0"] : ["15", "0", "30"])
            XCTAssertEqual(model.nativeThreadViewportToken, reader)
            XCTAssertEqual(model.threadRoot?.id, 100)
            XCTAssertEqual(model.replyDraft, "Still writing")
            XCTAssertEqual(model.error != nil, wrongChannel)
            XCTAssertFalse(model.messageContextUnavailable)
        }
        XCTAssertEqual(model.posts.map(\.id), [99, 100, 101])
    }

    func testLateRootAbsenceCannotCloseAReplacementThread() async throws {
        let model = try await model()
        await openContext(model, ids: [99, 100, 101])
        let first = try XCTUnwrap(model.posts.first(where: { $0.id == 100 }))
        let other = try XCTUnwrap(model.posts.first(where: { $0.id == 101 }))
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.page([])) }
        await model.openThread(first)
        let started = expectation(description: "Exact root read")
        var held: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, fields in
            if fields["thread_id"] != nil { request.respond(self.page([])) }
            else if fields["prev_count"] == "0" { held = request; started.fulfill() }
            else { request.respond(self.page([99, 101])) }
        }
        model.refreshMessages()
        await fulfillment(of: [started], timeout: 2)
        model.dismissThread()
        await model.openThread(other)
        let reader = model.nativeThreadViewportToken
        model.replyDraft = "Different thread"
        held?.respond(page([]))
        await model.historyTask?.value
        XCTAssertEqual(model.threadRoot?.id, 101)
        XCTAssertEqual(model.nativeThreadViewportToken, reader)
        XCTAssertEqual(model.replyDraft, "Different thread")
        XCTAssertNil(model.error)
    }

    func testExpandedThreadTextIsScopedToReaderAndJumpedReplyOpensInFull() async throws {
        let model = try await model()
        await openContext(model, ids: [100])
        let root = try XCTUnwrap(model.posts.first)
        var replyFields = row(101)
        replyFields["thread_id"] = root.id
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.response([replyFields])) }
        await model.openThread(root)
        let reply = try XCTUnwrap(model.replies.first)
        let reader = model.nativeThreadViewportToken
        XCTAssertEqual(model.threadExcerptLines(for: root), 8)
        XCTAssertEqual(model.threadExcerptLines(for: reply), 2)
        model.expandThreadMessage(reply, reader: reader)
        XCTAssertNil(model.threadExcerptLines(for: reply))
        XCTAssertEqual(model.threadExcerptLines(for: root), 8)
        await model.openThread(root, around: reply.id)
        XCTAssertNil(model.threadExcerptLines(for: reply))
        XCTAssertTrue(model.expandedThreadMessages.isEmpty)
        await model.openThread(root)
        model.expandThreadMessage(reply, reader: reader)
        XCTAssertEqual(model.threadExcerptLines(for: reply), 2)
    }

    func testOpenThreadCountUsesServerTotalOnPartialPages() async throws {
        let model = try await model()
        var rootFields = row(100)
        rootFields["comment_count"] = 41
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: rootFields))
        var reply = row(101)
        reply["thread_id"] = root.id
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.response([reply])) }
        await model.openThread(root)
        model.canLoadOlderReplies = true
        XCTAssertEqual(model.replies.count, 1)
        XCTAssertEqual(model.openThreadReplyCount, 41)
    }

    func testOpenThreadCountWithoutMetadataRequiresCompleteHistoryForCurrentRoot() async throws {
        let model = try await model()
        func post(_ id: Int64, channel: Int64 = 93, thread: Int64 = 0, deleted: Bool = false) throws -> ChatPost {
            var fields = row(id, channel: channel)
            fields["thread_id"] = thread
            if deleted { fields["delete_at"] = 1 }
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let root = try post(100)
        model.threadRoot = root
        XCTAssertNil(model.openThreadReplyCount)
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.page([])) }
        await model.openThread(root)
        XCTAssertEqual(model.openThreadReplyCount, 0)
        let reply = try post(101, thread: 100)
        model.replies = try [root, reply, reply, post(102, thread: 100, deleted: true),
                             post(103, thread: 99), post(104, channel: 94, thread: 100)]
        XCTAssertEqual(model.openThreadReplyCount, 1)
        model.canLoadNewerReplies = true
        XCTAssertNil(model.openThreadReplyCount)
        model.canLoadNewerReplies = false
        model.threadViewingContext = true
        XCTAssertNil(model.openThreadReplyCount)

        let other = try post(200)
        TimelineHistoryProtocol.route = { request, _ in request.respond(Data()) }
        await model.openThread(other)
        XCTAssertNil(model.openThreadReplyCount)
        model.error = nil
        XCTAssertNil(model.openThreadReplyCount)
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.page([])) }
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.openThreadReplyCount, 0)
    }

    func testLiveRootDeletionRetiresReplyEditorAndPreservesThreadDraft() async throws {
        let model = try await model()
        await openContext(model, ids: [99, 100, 101])
        let root = try XCTUnwrap(model.posts.first(where: { $0.id == 100 }))
        var reply = row(111)
        reply["thread_id"] = 100
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.response([reply])) }
        await model.openThread(root)
        model.replyDraft = "Still here"
        model.beginMessageEditing(owner: UUID(), post: try XCTUnwrap(model.replies.first))
        let ticket = model.nativeThreadViewportToken
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(93), "post_id": .integer(100)])))
        XCTAssertNil(model.activeMessageEditor)
        XCTAssertNil(model.threadRoot)
        XCTAssertTrue(model.replies.isEmpty)
        XCTAssertNotEqual(model.nativeThreadViewportToken, ticket)
        XCTAssertEqual(model.threadDrafts[100], "Still here")
        await model.openThread(root)
        XCTAssertNil(model.threadRoot)
    }
    func testLatestReaderStaysLatestDuringBottomOrOlderReaderRecovery() async throws {
        let model = try await model()
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.page(Array(71...100))) }
        model.loadSelection();await model.historyTask?.value
        model.noteTimelineViewport(postID:95,atBottom:true,token:model.historyViewportToken,account:model.accountGeneration,channelID:93)
        var anchor:String?
        TimelineHistoryProtocol.route = { request,fields in
            if fields["post_id"] != nil { anchor = fields["post_id"];request.respond(self.page(Array(65...95))) }
            else { request.respond(self.page(Array(71...100))) }
        }
        model.loadSelection(preservingViewport:true);await model.historyTask?.value
        XCTAssertNil(anchor);XCTAssertFalse(model.viewingMessageContext)
        model.noteTimelineViewport(postID:80,atBottom:false,token:model.historyViewportToken,account:model.accountGeneration,channelID:93)
        model.loadSelection(preservingViewport:true);await model.historyTask?.value
        XCTAssertEqual(anchor,"80");XCTAssertFalse(model.viewingMessageContext);XCTAssertNil(model.error)
    }
    func testLateNewerPageCannotPublishAfterChannelOrAccountChanges() async throws {
        for signOut in [false,true] {
            let model = try await model();await openContext(model,ids:[99,100])
            let began = expectation(description:"Page held")
            var held:TimelineHistoryProtocol?
            TimelineHistoryProtocol.route = { request,_ in held = request;began.fulfill() }
            let pending = Task { await model.loadNewer() };await fulfillment(of:[began],timeout:2)
            if signOut { model.signOutLocally() }
            else { model.selection = 94;model.posts = [] }
            held?.respond(page([100,101]));await pending.value
            XCTAssertTrue(model.posts.isEmpty);XCTAssertNil(model.error)
        }
    }
    func testPagingPreservesScrollMadeWhileEitherDirectionalRequestIsHeld() async throws {
        for newer in [false,true] {
            let model = try await model();await openContext(model,ids:Array(85...100))
            model.draft = "Keep the unsent draft"
            model.noteTimelineViewport(postID:90,atBottom:false,token:model.historyViewportToken,account:model.accountGeneration,channelID:93)
            let began = expectation(description:"Directional page held")
            var held:TimelineHistoryProtocol?
            TimelineHistoryProtocol.route = { request,_ in held = request;began.fulfill() }
            let pending = Task { if newer { await model.loadNewer() } else { await model.loadOlder() } }
            await fulfillment(of:[began],timeout:2)
            model.noteTimelineViewport(postID:97,atBottom:false,token:model.historyViewportToken,account:model.accountGeneration,channelID:93)
            held?.respond(page(newer ? Array(100...130) : Array(55...85)));await pending.value
            XCTAssertEqual(model.scrollPostID,97,"Completing the page must not undo input made while waiting")
            XCTAssertTrue(model.scrollAnchorAtTop);XCTAssertTrue(model.viewingMessageContext)
            XCTAssertEqual(model.draft,"Keep the unsent draft")
        }
    }
    func testWrongChannelPageIsRejectedWithoutChangingCurrentContext() async throws {
        let model = try await model();await openContext(model,ids:[99,100])
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.page([100,101],channel:94)) }
        await model.loadNewer()
        XCTAssertEqual(model.posts.map(\.id),[99,100]);XCTAssertNotNil(model.error);XCTAssertTrue(model.canLoadNewer)
    }
    func testLiveEditsAndDeletionWinOverInFlightNewerSnapshot() async throws {
        let model = try await model();await openContext(model,ids:[99,100])
        let began = expectation(description:"Page held")
        var held:TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request,fields in
            if fields["next_count"] == "30" { held = request;began.fulfill() }
            else { request.respond(self.response([self.row(101,message:"Canonical edit",updated:200)])) }
        }
        let pending = Task { await model.loadNewer() };await fulfillment(of:[began],timeout:2)
        model.handleLiveEvent(.init(name:"client.post.update",payload:.object(["channel_id":.integer(93),"post_id":.integer(101)])))
        for task in Array(model.eventTasks.values) { await task.value }
        model.handleLiveEvent(.init(name:"client.post.delete",payload:.object(["channel_id":.integer(93),"post_id":.integer(102)])))
        held?.respond(response([row(100),row(101,message:"Old snapshot"),row(102)]));await pending.value
        XCTAssertEqual(model.posts.map(\.id),[99,100,101]);XCTAssertEqual(model.posts.last?.message,"Canonical edit")
    }

    func testShowMessageRecoversAnOmittedReplyWithOneThreadScopedRead() async throws {
        let model = try await model()
        model.draft = "Unsent conversation draft"
        var reads: [[String: String]] = []
        TimelineHistoryProtocol.route = { request, fields in
            reads.append(fields)
            guard fields["thread_id"] != nil else { request.respond(self.page([70, 71])); return }
            var reply = self.row(fields["prev_count"] == "0" ? 100 : 99)
            reply["thread_id"] = 70
            request.respond(self.response([reply]))
        }
        XCTAssertTrue(model.navigateToMessage(channelID: 93, postID: 100, threadID: 70))
        await model.historyTask?.value
        XCTAssertEqual(model.threadRoot?.id, 70)
        XCTAssertEqual(model.replies.map(\.id), [99, 100])
        XCTAssertEqual(model.nativeThreadScrollPostID, 100)
        XCTAssertEqual(model.draft, "Unsent conversation draft")
        XCTAssertNil(model.error)
        XCTAssertEqual(reads.map { $0["prev_count"] }, ["15", "30", "0"])
        XCTAssertEqual(reads.last?["channel_id"], "93")
        XCTAssertEqual(reads.last?["thread_id"], "70")
        XCTAssertEqual(reads.last?["post_id"], "100")
        XCTAssertEqual(reads.last?["next_count"], "0")
    }

    func testMissingReplyAndWrongThreadResponseKeepNeighboursAndDrafts() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row(70)))
        var neighbor = row(99)
        neighbor["thread_id"] = 70
        var foreign = row(100)
        foreign["thread_id"] = 71
        model.threadDrafts[70] = "Unsent reply"
        for invalid in [false, true] {
            TimelineHistoryProtocol.route = { request, fields in
                let exact = fields["prev_count"] == "0"
                var successor = self.row(101)
                successor["thread_id"] = 70
                request.respond(self.response(exact ? (invalid ? [foreign] : []) : (invalid ? [neighbor,successor] : [neighbor])))
            }
            await model.openThread(root, around: 100)
            XCTAssertEqual(model.replies.map(\.id), [99])
            XCTAssertEqual(model.replyDraft, "Unsent reply")
            XCTAssertEqual(model.threadContextIssue, invalid ? .lookupFailed : .unavailable)
            XCTAssertEqual(model.nativeThreadScrollPostID, 99)
            for neighbour in model.replies { XCTAssertNil(model.jumpHighlightStart(for: neighbour, inThread: true)) }
            XCTAssertNil(model.error)
            if invalid {
                var recovered = row(100)
                recovered["thread_id"] = 70
                var later = row(101)
                later["thread_id"] = 70
                TimelineHistoryProtocol.route = { request,_ in request.respond(self.response([neighbor,later])) }
                await model.loadNewerReplies()
                XCTAssertFalse(model.canLoadNewerReplies)
                var reads = 0
                TimelineHistoryProtocol.route = { request, fields in
                    reads += 1
                    XCTAssertEqual(fields["prev_count"],"0")
                    XCTAssertEqual(fields["next_count"],"0")
                    XCTAssertEqual(fields["post_id"],"100")
                    request.respond(self.response([recovered]))
                }
                await model.retryThreadContext(reader: UUID())
                XCTAssertEqual(reads, 0)
                await model.retryThreadContext(reader: model.nativeThreadViewportToken)
                XCTAssertEqual(reads, 1)
                XCTAssertEqual(model.replies.map(\.id), [99, 100, 101])
                XCTAssertFalse(model.canLoadNewerReplies)
                XCTAssertEqual(model.nativeThreadScrollPostID, 100)
                XCTAssertNil(model.threadContextIssue)
                XCTAssertEqual(model.replyDraft, "Unsent reply")
            }
            model.closeThread()
            XCTAssertNil(model.threadContextIssue)
            XCTAssertEqual(model.threadDrafts[70], "Unsent reply")
        }
    }

    func testShowMessageCanRetryAnInterruptedFirstReplyPageWithoutLosingDrafts() async throws {
        let model = try await model()
        model.draft = "Main draft"
        model.threadDrafts[70] = "Reply draft"
        var failPage = true
        var reads: [String] = []
        TimelineHistoryProtocol.route = { request, fields in
            guard fields["thread_id"] == "70" else { request.respond(self.page([70])); return }
            reads.append(fields["post_id"] ?? "")
            if failPage { request.client?.urlProtocol(request,didFailWithError:URLError(.networkConnectionLost)); return }
            var reply = self.row(100)
            reply["thread_id"] = 70
            request.respond(self.response([reply]))
        }
        XCTAssertTrue(model.navigateToMessage(channelID:93,postID:100,threadID:70))
        await model.historyTask?.value
        XCTAssertEqual(model.threadContextIssue,.lookupFailed)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.replyDraft,"Reply draft")
        let reader = model.nativeThreadViewportToken
        await model.retryThreadContext(reader:UUID())
        XCTAssertEqual(reads,["100"])
        failPage = false
        await model.retryThreadContext(reader:reader)
        XCTAssertEqual(reads,["100","100"])
        XCTAssertEqual(model.nativeThreadScrollPostID,100)
        XCTAssertEqual(model.replies.map(\.id),[100])
        XCTAssertNil(model.threadContextIssue)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.draft,"Main draft")
        XCTAssertEqual(model.replyDraft,"Reply draft")
    }

    func testDeletedReplyFromThePageOrExactLookupShowsUnavailableAndPositionsAtItsNeighbour() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row(70)))
        var target = row(100)
        target["thread_id"] = 70
        target["delete_at"] = 1000
        var previous = row(99)
        previous["thread_id"] = 70
        for inclusive in [true,false] {
            var reads = 0
            TimelineHistoryProtocol.route = { request,fields in
                reads += 1
                request.respond(self.response(fields["prev_count"] == "0" ? [target] : inclusive ? [previous,target] : [previous]))
            }
            await model.openThread(root,around:100)
            XCTAssertEqual(model.threadContextIssue,.unavailable)
            XCTAssertEqual(model.nativeThreadScrollPostID,99)
            await model.retryThreadContext(reader:model.nativeThreadViewportToken)
            XCTAssertEqual(reads,inclusive ? 1 : 2)
            XCTAssertNil(model.error)
        }
    }

    func testClosingThreadDuringExactReplyLookupRejectsItsLateResult() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row(70)))
        let began = expectation(description: "Exact lookup held")
        var held: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, fields in
            if fields["prev_count"] == "0" { held = request; began.fulfill() }
            else { request.respond(self.page([])) }
        }
        let open = Task { await model.openThread(root, around: 100) }
        await fulfillment(of: [began], timeout: 2)
        model.closeThread()
        var reply = row(100)
        reply["thread_id"] = 70
        held?.respond(response([reply]))
        await open.value
        XCTAssertNil(model.threadRoot)
        XCTAssertNil(model.nativeThreadScrollPostID)
        XCTAssertNil(model.threadContextIssue)
        XCTAssertFalse(model.loadingThread)
        XCTAssertTrue(model.replies.isEmpty)
        XCTAssertNil(model.error)
    }

    func testDeletionDuringExactReplyLookupWinsOverTheDelayedResponse() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row(70)))
        let began = expectation(description: "Exact reply read held")
        var held: TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request, fields in
            if fields["thread_id"] == nil { request.respond(self.page([70])); return }
            if fields["prev_count"] == "0" { held = request; began.fulfill(); return }
            var previous = self.row(99)
            previous["thread_id"] = 70
            request.respond(self.response([previous]))
        }
        let open = Task { await model.openThread(root, around: 100) }
        await fulfillment(of: [began], timeout: 2)
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object([
            "channel_id": .integer(93), "thread_id": .integer(70), "post_id": .integer(100)
        ])))
        var stale = row(100)
        stale["thread_id"] = 70
        held?.respond(response([stale]))
        await open.value
        for task in Array(model.eventTasks.values) { await task.value }
        XCTAssertEqual(model.replies.map(\.id), [99])
        XCTAssertEqual(model.threadContextIssue, .unavailable)
        XCTAssertNil(model.error)
    }

    func testThreadContextRefreshKeepsConcurrentCanonicalEditAndDeletionButExcludesUnrelatedNewReply() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row(1)))
        func reply(_ id:Int64,message:String = "Synthetic snapshot") -> [String:Any] {
            var value = row(id,message:message);value["thread_id"] = 1;return value
        }
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.response((46...61).map { reply(Int64($0)) })) }
        await model.openThread(root,around:60)
        let began = expectation(description:"Context window held")
        var held:TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request,fields in
            if fields["prev_count"] == "15" { held = request;began.fulfill() }
            else if fields["post_id"] == "60" { request.respond(self.response([reply(60,message:"New canonical edit")])) }
            else if fields["post_id"] == "999" { request.respond(self.response([reply(999,message:"Unrelated newest reply")])) }
            else { request.respond(self.response([self.row(1)])) }
        }
        let pending = Task { await model.refreshOpenThreadPreservingReader() }
        await fulfillment(of:[began],timeout:2)
        for id:Int64 in [60,999] {
            model.handleLiveEvent(.init(name:"client.post.update",payload:.object(["channel_id":.integer(93),"post_id":.integer(id),"thread_id":.integer(1)])))
            for task in Array(model.eventTasks.values) { await task.value }
        }
        model.handleLiveEvent(.init(name:"client.post.delete",payload:.object(["channel_id":.integer(93),"post_id":.integer(61),"thread_id":.integer(1)])))
        held?.respond(response((55...65).filter { $0 != 60 }.map { reply(Int64($0)) }));await pending.value
        XCTAssertEqual(model.replies.map(\.id),Array(46...65).filter { $0 != 61 })
        XCTAssertEqual(model.replies.first(where:{ $0.id == 60 })?.message,"New canonical edit")
        XCTAssertFalse(model.replies.contains(where:{ $0.id == 999 }));XCTAssertTrue(model.threadViewingContext)
        XCTAssertTrue(model.canLoadNewerReplies)
    }
    func testLiveSuccessorJoinsAThreadOpenedAtItsNewestReplyWithoutReplacingTheReader() async throws {
        let model = try await model()
        defer { model.signOutLocally() }
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row(70)))
        func reply(_ id: Int64) -> [String:Any] {
            var value = row(id)
            value["thread_id"] = 70
            return value
        }
        TimelineHistoryProtocol.route = { request, _ in request.respond(self.response([reply(90)])) }
        await model.openThread(root, around: 90)
        let reader = model.nativeThreadViewportToken
        XCTAssertFalse(model.canLoadNewerReplies)
        TimelineHistoryProtocol.route = { request, fields in
            if fields["next_count"] == "30" { request.respond(self.response([reply(90),reply(91)])) }
            else if fields["thread_id"] == "70" { request.respond(self.response([reply(91)])) }
            else { request.respond(self.response([self.row(70)])) }
        }
        model.handleLiveEvent(.init(name:"client.post.create",payload:.object(["channel_id":.integer(93),"post_id":.integer(91),"thread_id":.integer(70)])))
        for task in Array(model.eventTasks.values) { await task.value }
        XCTAssertEqual(model.replies.map(\.id),[90,91])
        XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertEqual(model.nativeThreadViewportToken,reader)
        XCTAssertEqual(model.nativeThreadScrollPostID,90)
    }

    func testForwardReplyPageKeepsCanonicalEditAndConfirmedDeletionOverHeldSnapshot() async throws {
        let model = try await model()
        let root = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row(1)))
        func reply(_ id:Int64,message:String = "Synthetic stale reply")->[String:Any] {
            var value = row(id,message:message);value["thread_id"] = 1;return value
        }
        TimelineHistoryProtocol.route = { request,_ in request.respond(self.response([reply(89),reply(90),reply(91)])) }
        await model.openThread(root,around:90)
        let began = expectation(description:"Forward reply page held"),token = model.nativeThreadViewportToken
        var held:TimelineHistoryProtocol?
        TimelineHistoryProtocol.route = { request,fields in
            if fields["next_count"] == "30" { held = request;began.fulfill() }
            else if fields["post_id"] == "91" { request.respond(self.response([reply(91,message:"Canonical later edit")])) }
            else { request.respond(self.response([self.row(1)])) }
        }
        let pending = Task { await model.loadNewerReplies() };await fulfillment(of:[began],timeout:2)
        model.handleLiveEvent(.init(name:"client.post.update",payload:.object(["channel_id":.integer(93),"post_id":.integer(91),"thread_id":.integer(1)])))
        for task in Array(model.eventTasks.values) { await task.value }
        model.handleLiveEvent(.init(name:"client.post.delete",payload:.object(["channel_id":.integer(93),"post_id":.integer(92),"thread_id":.integer(1)])))
        held?.respond(response([reply(90),reply(91),reply(92)]));await pending.value
        XCTAssertEqual(model.replies.map(\.id),[89,90,91]);XCTAssertEqual(model.replies.last?.message,"Canonical later edit")
        XCTAssertEqual(model.nativeThreadViewportToken,token);XCTAssertFalse(model.threadViewingContext)
        XCTAssertFalse(model.canLoadNewerReplies);XCTAssertFalse(model.loadingThread)
    }
}

private final class TimelineHistoryProtocol:URLProtocol {
    static var route:((TimelineHistoryProtocol,[String:String])->Void)?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.lastPathComponent == "SYNO.API.Info" {
            respond(Data(#"{"success":true,"data":{"SYNO.Chat.Post":{"path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"}}}"#.utf8));return
        }
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream,data.isEmpty {
            stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer,maxLength:buffer.count);if count <= 0 { break };data.append(contentsOf:buffer.prefix(count)) }
        }
        var components = URLComponents();components.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        let fields = Dictionary((components.queryItems ?? []).map{($0.name,$0.value ?? "")},uniquingKeysWith:{$1})
        Self.route?(self,fields)
    }
    func respond(_ data:Data) {
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
