import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor
final class ChatThreadHistoryTests: XCTestCase {
    private func post(_ id: Int64) -> [String: Any] {
        ["post_id": id, "channel_id": 23, "creator_id": 20, "message": "Synthetic", "type": "normal",
         "create_at": Double(id), "thread_id": 1]
    }
    private func setup(pages: [([Int64], TimeInterval)]) async throws -> (NativeChatPreviewModel, ChatPost) {
        ThreadHistoryStub.configure(pages.map { ids, delay in
            (try! JSONSerialization.data(withJSONObject: ["success": true, "data": ["posts": ids.map { self.post($0) }]]), delay)
        })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThreadHistoryStub.self]
        let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://synthetic.test")!, sid: "s", synoToken: "t"),
                                    network: URLSession(configuration: config))
        try await api.discover()
        let model = NativeChatPreviewModel(client: api)
        model.notificationRouting.activate(scope: String(repeating: "a", count: 64))
        model.selection = 23
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":23,"name":"Synthetic","type":"anonymous","encrypted":false,"unread":0}"#.utf8))]
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: post(1)))
        return (model, root)
    }

    /// A reaction to a reply above the loaded page must not join that page: earlier replies are loaded from its first row.
    func testAChangedReplyAboveTheLoadedPageDoesNotHideTheRepliesInBetween() async throws {
        let change = ChatLiveEvent(name: "client.post.update", payload: .object(["channel_id": .integer(23), "post_id": .integer(20), "thread_id": .integer(1)]))
        for duringRead in [false, true] {
            let (model, root) = try await setup(pages: [(Array(61...90), duringRead ? 0.3 : 0), ([20], 0), ([1], 0), (Array(31...61), 0)])
            model.connected = true; model.liveStatus = .live
            var updated: [Int64] = []
            let changes = model.collectionChanges.sink { if case .updated(let post) = $0.state { updated.append(post.id) } }
            defer { changes.cancel() }
            let opening = Task { await model.openThread(root) }
            if duringRead {
                for _ in 0..<200 where ThreadHistoryStub.remainingPages == 4 { try await Task.sleep(nanoseconds: 1_000_000) }
                XCTAssertTrue(model.loadingThread)
            } else { await opening.value }
            model.handleLiveEvent(change)
            for _ in 0..<500 where ThreadHistoryStub.remainingPages > 1 || !updated.contains(20) { try await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertTrue(updated.contains(20))
            if duringRead { XCTAssertTrue(model.loadingThread, "The change arrived before the page") }
            await opening.value
            XCTAssertEqual(model.replies.map(\.id), Array(61...90)); XCTAssertTrue(model.canLoadOlderReplies)
            await model.loadOlderReplies()
            XCTAssertEqual(model.replies.map(\.id), Array(31...90))
        }
    }

    func testNotificationWaitsForEditorThenOpensExactMessageOnce() async throws {
        let (model,original) = try await setup(pages:[([500,501,502],0)])
        model.connected = true;model.liveStatus = .live;model.posts = [original]
        let owner = UUID();model.beginMessageEditing(owner:owner,post:original)
        let session = try XCTUnwrap(model.messageEditorSession(owner:owner))
        model.draft = "Unsent composer café 😀"
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo:["nativeAccountScope":String(repeating:"a",count:64),"nativeChannelID":"23","nativePostID":"501"])))
        XCTAssertEqual(model.activeMessageEditor,owner)
        XCTAssertEqual(model.messageEditorSession(owner:owner),session)
        XCTAssertEqual(model.posts.map(\.id),[original.id])
        XCTAssertFalse(model.openPendingNotification())
        model.selectConversation(nil)
        XCTAssertFalse(model.navigateToMessage(channelID:23,postID:502))
        model.loadSelection(returningToLatest:true)
        model.endMessageEditing(owner:owner)
        for _ in 0..<50 {
            if model.viewingMessageContext { break }
            try await Task.sleep(nanoseconds:5_000_000)
        }
        await model.historyTask?.value
        XCTAssertTrue(model.viewingMessageContext)
        XCTAssertEqual(model.posts.map(\.id),[500,501,502])
        XCTAssertEqual(model.scrollPostID,501)
        XCTAssertEqual(model.draft,"Unsent composer café 😀")
        XCTAssertFalse(model.openPendingNotification(),"The queued click is consumed once")
    }

    func testSidebarSelectionCannotDiscardActiveEditor() async throws {
        let (model,original) = try await setup(pages:[])
        model.posts = [original]
        let owner = UUID();model.beginMessageEditing(owner:owner,post:original)
        let session = try XCTUnwrap(model.messageEditorSession(owner:owner))
        model.selectConversation(nil)
        XCTAssertEqual(model.selection,23)
        XCTAssertEqual(model.activeMessageEditor,owner)
        XCTAssertEqual(model.messageEditorSession(owner:owner),session)
        XCTAssertEqual(model.posts.map(\.id),[original.id])
        XCTAssertNotNil(model.error)
    }

    func testNotificationWaitsForAuthenticatedLiveStateThenLoadsExactContext() async throws {
        let (model, _) = try await setup(pages: [([500, 501, 502], 0)])
        model.selection = nil
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": String(repeating: "a", count: 64), "nativeChannelID": "23", "nativePostID": "501"])))
        XCTAssertNil(model.selection)
        model.connected = true
        XCTAssertFalse(model.openPendingNotification(), "Initial history must not consume the destination before the handshake")
        model.liveStatus = .live
        XCTAssertTrue(model.openPendingNotification())
        XCTAssertEqual(model.selection, 23)
        model.loadSelection()
        for _ in 0..<200 where model.loadingHistory { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(model.scrollPostID, 501)
        XCTAssertTrue(model.viewingMessageContext)
        XCTAssertEqual(model.posts.map(\.id), [500, 501, 502])
        XCTAssertFalse(model.openPendingNotification(), "The click is consumed once")
    }
#if DEBUG
    func testNativeThreadViewportScopeChangesForContextLatestAndCloseButNotOlderPage() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0),(Array(31...61),0),(Array(81...86),0),(Array(61...90),0)])
        let initial = model.nativeThreadViewportToken
        await model.openThread(root)
        let first = model.nativeThreadViewportToken
        XCTAssertNotEqual(first,initial);XCTAssertNil(model.nativeThreadScrollPostID)
        await model.loadOlderReplies()
        XCTAssertEqual(model.nativeThreadViewportToken,first);XCTAssertEqual(model.replies.map(\.id),Array(31...90))
        await model.openThread(root,around:85)
        let context = model.nativeThreadViewportToken
        XCTAssertNotEqual(context,first);XCTAssertEqual(model.nativeThreadScrollPostID,85);XCTAssertTrue(model.threadViewingContext)
        await model.openThread(root)
        let latest = model.nativeThreadViewportToken
        XCTAssertNotEqual(latest,context);XCTAssertNil(model.nativeThreadScrollPostID);XCTAssertFalse(model.threadViewingContext)
        model.replyDraft = "Synthetic retained reply draft"
        model.closeThread()
        XCTAssertNotEqual(model.nativeThreadViewportToken,latest);XCTAssertNil(model.nativeThreadScrollPostID)
        XCTAssertNil(model.threadRoot);XCTAssertTrue(model.replies.isEmpty)
        XCTAssertEqual(model.threadDrafts[root.id],"Synthetic retained reply draft")
    }
    /// The Threads list and notifications open a thread at a chosen reply. When that is the newest one,
    /// the reader is at the end of the thread: it can be marked read, and later replies join it.
    func testOpeningAtTheNewestReplyIsTheLatestPage() async throws {
        let (model, root) = try await setup(pages: [([10,11,12],0),([13],0)])
        model.connected = true; model.liveStatus = .live
        await model.openThread(root, around: 12)
        XCTAssertEqual(model.replies.map(\.id), [10,11,12])
        XCTAssertFalse(model.threadViewingContext, "Nothing newer exists to return to")
        XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertNil(model.threadContextIssue)
        XCTAssertNil(model.threadExcerptLines(for: try XCTUnwrap(model.replies.last)), "The chosen reply opens in full")
        XCTAssertNil(model.notificationVisibleLocation?.threadID)
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        XCTAssertEqual(model.notificationVisibleLocation?.threadID, root.id, "The open thread counts as being read")
        model.handleLiveEvent(ChatLiveEvent(name: "client.post.create", payload: .object(["channel_id": .integer(23), "post_id": .integer(13), "thread_id": .integer(1)])))
        for _ in 0..<500 where model.replies.last?.id != 13 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(model.replies.map(\.id), [10,11,12,13], "A new reply appears without another click")
        XCTAssertFalse(model.canLoadNewerReplies)
    }

    func testOpeningBeforeTheNewestReplyStaysInHistory() async throws {
        let (model, root) = try await setup(pages: [([10,11,12],0)])
        await model.openThread(root, around: 11)
        XCTAssertEqual(model.replies.map(\.id), [10,11])
        XCTAssertTrue(model.threadViewingContext); XCTAssertTrue(model.canLoadNewerReplies)
        XCTAssertEqual(model.nativeThreadScrollPostID, 11)
        model.connected = true; model.liveStatus = .live
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        XCTAssertNil(model.notificationVisibleLocation?.threadID, "Older history must not mark the thread read")
    }

    func testFailedJumpToLatestKeepsHistoricalReplyAndCanRetry() async throws {
        let (model, root) = try await setup(pages: [([10,11,12],0)])
        await model.openThread(root, around: 11)
        model.replyDraft = "Unsent thread reply"
        let reader = model.nativeThreadViewportToken
        let page = model.replies.map(\.id)
        let foreign = ["post_id":20,"channel_id":24,"thread_id":1,"creator_id":20] as [String: Any]
        let malformed = try JSONSerialization.data(withJSONObject: ["success":true,"data":["posts":[foreign]]])
        let latest = try JSONSerialization.data(withJSONObject: ["success":true,"data":["posts":[post(19),post(20)]]])
        ThreadHistoryStub.configure([(malformed,0),(latest,0)])
        await model.returnToLatestThreadReplies(reader: reader)
        XCTAssertTrue(model.latestThreadPageFailed)
        XCTAssertEqual(model.nativeThreadViewportToken, reader)
        XCTAssertEqual(model.nativeThreadScrollPostID, 11)
        XCTAssertEqual(model.replies.map(\.id), page)
        XCTAssertTrue(model.threadViewingContext)
        XCTAssertTrue(model.canLoadNewerReplies)
        XCTAssertFalse(model.loadingThread)

        await model.returnToLatestThreadReplies(reader: reader)
        XCTAssertFalse(model.latestThreadPageFailed)
        XCTAssertFalse(model.threadViewingContext)
        XCTAssertNotEqual(model.nativeThreadViewportToken, reader)
        XCTAssertNil(model.nativeThreadScrollPostID)
        XCTAssertEqual(model.replies.map(\.id), [19,20])
        XCTAssertEqual(model.replyDraft, "Unsent thread reply")
        XCTAssertFalse(model.loadingThread)
    }

    func testLatestReplyPageCannotReplaceAnotherThreadReader() async throws {
        let (model, root) = try await setup(pages: [([10,11,12],0),([20],0.15),([14,15,16],0)])
        await model.openThread(root, around: 11)
        let reader = model.nativeThreadViewportToken
        let began = expectation(description: "Latest page requested")
        ThreadHistoryStub.whenFirstPageRequested { began.fulfill() }
        let earlier = Task { await model.returnToLatestThreadReplies(reader: reader) }
        await fulfillment(of: [began], timeout: 1)
        await model.openThread(root, around: 15)
        await earlier.value
        XCTAssertNotEqual(model.nativeThreadViewportToken, reader)
        XCTAssertTrue(model.threadViewingContext)
        XCTAssertEqual(model.nativeThreadScrollPostID, 15)
        XCTAssertEqual(model.replies.map(\.id), [14,15])
        XCTAssertFalse(model.loadingThread)
        XCTAssertFalse(model.latestThreadPageFailed)
    }

    func testRejectedThreadOpenCannotReplaceCurrentViewportIntent() async throws {
        let (model,root) = try await setup(pages:[([80,81,82],0)])
        await model.openThread(root,around:81)
        let token = model.nativeThreadViewportToken
        let foreign = try JSONDecoder().decode(ChatPost.self,from:Data(#"{"post_id":2,"channel_id":999,"creator_id":20,"message":"Synthetic inaccessible","type":"normal","create_at":2}"#.utf8))
        await model.openThread(foreign,around:99)
        XCTAssertEqual(model.nativeThreadViewportToken,token);XCTAssertEqual(model.nativeThreadScrollPostID,81)
        XCTAssertEqual(model.threadRoot?.id,root.id);XCTAssertEqual(model.replies.map(\.id),[80,81])
    }
#endif

    func testExplicitNavigationSupersedesNotificationQueuedDuringReconnect() async throws {
        for action in ["sidebar", "message", "latest", "thread", "dismissThread"] {
            let (model, root) = try await setup(pages:[([500,501,502],0)])
            defer { model.signOutLocally() }
            let other = try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":24,"name":"Other","type":"private","encrypted":false,"unread":0}"#.utf8))
            model.channels.append(other)
            model.connected = true
            model.draft = "Draft in the original conversation"
            let click = try XCTUnwrap(ChatNotificationDestination(userInfo:["nativeAccountScope":String(repeating:"a",count:64),"nativeChannelID":"23","nativePostID":"501"]))
            if action == "dismissThread" { await model.openThread(root) }
            model.receiveNotification(click)
            switch action {
            case "thread": await model.openThread(root)
            case "dismissThread": model.dismissThread()
            case "sidebar": model.selectConversation(other.id)
            case "message": XCTAssertTrue(model.navigateToMessage(channelID:23,postID:502))
            default: model.loadSelection(returningToLatest:true)
            }
            await model.historyTask?.value
            model.liveStatus = .live
            XCTAssertFalse(model.openPendingNotification(),"Reconnect must respect the later \(action) choice")
            XCTAssertEqual(model.selection,action == "sidebar" ? 24 : 23)
            if action == "message" { XCTAssertEqual(model.scrollPostID,502) }
            if action == "thread" { XCTAssertEqual(model.threadRoot?.id,root.id) }
            if action == "dismissThread" { XCTAssertNil(model.threadRoot) }
            model.selectConversation(23)
            XCTAssertEqual(model.draft,"Draft in the original conversation")
        }
    }

    func testSidebarEchoAndRejectedLinkPreserveQueuedClickUntilReconnect() async throws {
        let (model, _) = try await setup(pages:[([500,501,502],0)])
        defer { model.signOutLocally() }
        model.connected = true
        let click = try XCTUnwrap(ChatNotificationDestination(userInfo:["nativeAccountScope":String(repeating:"a",count:64),"nativeChannelID":"23","nativePostID":"501"]))
        model.receiveNotification(click)
        model.selectConversation(model.selection)
        XCTAssertFalse(model.navigateToMessage(channelID:999,postID:502))
        model.liveStatus = .live
        XCTAssertTrue(model.openPendingNotification())
        await model.historyTask?.value
        XCTAssertEqual(model.scrollPostID,501)
        XCTAssertFalse(model.openPendingNotification())
    }

    func testBackToLatestSupersedesMessageLinkBeforeSelectionLoads() async throws {
        let (model, _) = try await setup(pages:[([800,801],0)])
        defer { model.signOutLocally() }
        model.selection = nil
        XCTAssertTrue(model.navigateToMessage(channelID:23,postID:501))
        model.loadSelection(returningToLatest:true)
        await model.historyTask?.value
        XCTAssertFalse(model.viewingMessageContext)
        XCTAssertEqual(model.posts.map(\.id),[800,801])
        XCTAssertNil(ThreadHistoryStub.requests.last?["post_id"])
    }

    func testNotificationOpensNewlyJoinedConversationAfterSidebarLookup() async throws {
        let (model, _) = try await setup(pages:[([500,501,502],0)])
        defer { model.signOutLocally() }
        model.connected = true;model.liveStatus = .live
        let other = try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":24,"name":"Other","type":"private","encrypted":false,"unread":0}"#.utf8))
        model.channels = [other];model.selection = 24
        model.draft = "A draft in the previous conversation"
        ThreadHistoryStub.setFirstMembershipResponse(ThreadHistoryStub.joinedChannels,delay:0.06)
        model.receiveNotification(try missingSidebarClick())
        try await waitForNotification { ThreadHistoryStub.membershipReads == 1 }
        XCTAssertTrue(model.checkingNotificationConversation)
        for _ in 0..<3 { model.handleLiveEvent(.init(name:"client.notification.create",payload:.object([:]))) }
        try await waitForNotification { model.notificationRouting.pending == nil }
        XCTAssertEqual(model.selection,23)
        model.loadSelection()
        await model.historyTask?.value
        XCTAssertEqual(model.scrollPostID,501)
        XCTAssertEqual(model.drafts[24],"A draft in the previous conversation")
        XCTAssertFalse(model.openPendingNotification())
        try await waitForNotification { ThreadHistoryStub.membershipReads == 2 }
        XCTAssertFalse(model.checkingNotificationConversation)
    }

    func testNativeTimelineDisplaysNotificationTargetAfterJoiningSidebarRefresh() async throws {
        let (model, _) = try await setup(pages:[])
        let other = try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":24,"name":"Other","type":"private","encrypted":false,"unread":0}"#.utf8))
        model.connected = true;model.liveStatus = .live;model.channels = [other];model.selection = 24
        model.draft = "Draft in the previous conversation"
        let posts = (500...502).map { id -> [String:Any] in
            ["post_id":id,"channel_id":23,"creator_id":20,"message":"Synthetic message \(id)","type":"normal","create_at":id,"thread_id":0]
        }
        ThreadHistoryStub.configure([(try JSONSerialization.data(withJSONObject:["success":true,"data":["posts":posts]]),0)])
        _ = NSApplication.shared
        let host = NSHostingView(rootView:NativeChatPreviewView(model:model,appearancePreferences:.init(defaults:nil)).usingNativeMessageViewport())
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:1120,height:760),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = host
        defer { window.contentView = nil;window.close();model.signOutLocally() }
        func timeline(in view:NSView) -> NativeVirtualTimeline.Document? {
            if let document = view as? NativeVirtualTimeline.Document { return document }
            for child in view.subviews { if let document = timeline(in:child) { return document } }
            return nil
        }
        try await waitForNotification { host.layoutSubtreeIfNeeded();return timeline(in:host) != nil }
        model.receiveNotification(try missingSidebarClick())
        try await waitForNotification {
            host.layoutSubtreeIfNeeded()
            guard let document = timeline(in:host), let row = document.canonicalRows.firstIndex(of:.post(501)),
                  let clip = document.enclosingScrollView?.documentVisibleRect else { return false }
            return model.scrollPostID == 501 && document.hostedView(forRow:row) != nil && document.rect(ofRow:row).intersects(clip)
        }
        XCTAssertEqual(model.selection,23)
        XCTAssertEqual(model.drafts[24],"Draft in the previous conversation")
        XCTAssertFalse(window.isVisible)
    }

    private func missingSidebarClick() throws -> ChatNotificationDestination {
        try XCTUnwrap(ChatNotificationDestination(userInfo:["nativeAccountScope":String(repeating:"a",count:64),"nativeChannelID":"23","nativePostID":"501"]))
    }

    private func waitForNotification(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertTrue(condition())
    }

    func testFailedNotificationMembershipReadRetainsClickForRetryWithoutASelection() async throws {
        let (model, _) = try await setup(pages:[([500,501,502],0)])
        defer { model.signOutLocally() }
        model.connected = true;model.liveStatus = .live;model.selection = nil;model.channels = []
        ThreadHistoryStub.setFirstMembershipResponse(Data(#"{"success":false,"error":{"code":102}}"#.utf8))
        let click = try missingSidebarClick()
        model.receiveNotification(click)
        try await waitForNotification { model.notificationLookupFailed }
        XCTAssertEqual(model.notificationRouting.pending,click)
        XCTAssertNil(model.selection)
        XCTAssertTrue(model.openPendingNotification())
        try await waitForNotification { model.selection == 23 }
        XCTAssertFalse(model.notificationLookupFailed)
        XCTAssertFalse(model.openPendingNotification())
        XCTAssertEqual(ThreadHistoryStub.membershipReads,2)
    }

    func testLateMembershipResponseCannotUndoANewerNavigationOrReopenAfterSignOut() async throws {
        for signOut in [false,true] {
            let (model, _) = try await setup(pages:[])
            model.connected = true;model.liveStatus = .live;model.selection = nil;model.channels = []
            ThreadHistoryStub.setFirstMembershipResponse(ThreadHistoryStub.joinedChannels,delay:0.06)
            model.receiveNotification(try missingSidebarClick())
            try await waitForNotification { ThreadHistoryStub.membershipReads == 1 }
            if signOut { model.signOutLocally() } else { model.selectConversation(24) }
            try await Task.sleep(nanoseconds:110_000_000)
            XCTAssertTrue(model.channels.isEmpty)
            XCTAssertEqual(model.selection,signOut ? nil : 24)
            XCTAssertNil(model.notificationRouting.pending)
            XCTAssertFalse(model.notificationLookupFailed)
            model.signOutLocally()
        }
    }

    func testUnjoinedOrClosedNotificationDestinationIsExcludedFromSidebar() async throws {
        for state in [("is_joined",false),("is_closed",true)] {
            let (model, _) = try await setup(pages:[])
            defer { model.signOutLocally() }
            let current = try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":24,"name":"Other","type":"private","encrypted":false,"unread":0}"#.utf8))
            model.connected = true;model.liveStatus = .live;model.channels = [current];model.selection = current.id
            let target: [String:Any] = ["channel_id":23,"name":"Target","type":"private","encrypted":false,"unread":0,state.0:state.1]
            let other: [String:Any] = ["channel_id":24,"name":"Other","type":"private","encrypted":false,"unread":0]
            let data = try JSONSerialization.data(withJSONObject:["success":true,"data":["channels":[target,other]]])
            ThreadHistoryStub.setFirstMembershipResponse(data)
            model.receiveNotification(try missingSidebarClick())
            try await waitForNotification { model.notificationRouting.pending == nil }
            XCTAssertEqual(model.channels.map(\.id),[24])
            XCTAssertEqual(model.selection,24)
            XCTAssertEqual(model.visibleNotices.map(\.text),["This notification's conversation is no longer available."])
            XCTAssertEqual(ThreadHistoryStub.membershipReads,1)
        }
    }

    func testNotificationForInaccessibleConversationDoesNotChangeSelection() async throws {
        let (model, _) = try await setup(pages: [])
        model.connected = true
        model.liveStatus = .live
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": String(repeating: "a", count: 64), "nativeChannelID": "999", "nativePostID": "1"])))
        for _ in 0..<200 where model.notificationRouting.pending != nil { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertEqual(model.selection, 23)
        XCTAssertEqual(model.visibleNotices.map(\.text),["This notification's conversation is no longer available."])
        XCTAssertFalse(model.openPendingNotification())
    }

    func testReconnectHistoryRefreshRetainsOpenThreadAndDrafts() async throws {
        let (model, root) = try await setup(pages: [([100], 0), ([900], 0.01), ([1], 0), ([101], 0)])
        await model.openThread(root)
        model.draft = "Unsent main draft"
        model.replyDraft = "Unsent reply draft"
        model.loadSelection(preservingThread: true)
        XCTAssertEqual(model.threadRoot?.id, root.id)
        XCTAssertEqual(model.replies.map(\.id), [100])
        for _ in 0..<200 where model.loadingHistory { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertFalse(model.loadingHistory)
        XCTAssertEqual(model.posts.map(\.id), [900])
        XCTAssertEqual(model.threadRoot?.id, root.id)
        XCTAssertEqual(model.replies.map(\.id), [101])
        XCTAssertEqual(model.draft, "Unsent main draft")
        XCTAssertEqual(model.replyDraft, "Unsent reply draft")
    }

    func testClosingThreadDuringReconnectRefreshDoesNotReopenIt() async throws {
        let (model, root) = try await setup(pages: [([100], 0), ([900], 0.05)])
        await model.openThread(root)
        let started = expectation(description: "Reconnect history requested")
        ThreadHistoryStub.whenFirstPageRequested { started.fulfill() }
        model.loadSelection(preservingThread: true)
        await fulfillment(of: [started], timeout: 1)
        model.closeThread()
        for _ in 0..<200 where model.loadingHistory { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertFalse(model.loadingHistory)
        XCTAssertEqual(model.posts.map(\.id), [900])
        XCTAssertNil(model.threadRoot)
        XCTAssertTrue(model.replies.isEmpty)
    }

    func testReconnectRetainsLoadedOlderRepliesAndThreadTicketWhileRefreshingBothWindows() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0),(Array(31...61),0),
            ([900],0),([1],0),(Array(45...55).filter { $0 != 49 },0),(Array(62...91),0)])
        await model.openThread(root);await model.loadOlderReplies()
        let token = model.nativeThreadViewportToken
        model.noteThreadViewport(postID:50,atBottom:false,token:token,account:model.accountGeneration,channelID:23,rootID:1)
        model.draft = "Unsent main";model.replyDraft = "Unsent thread"
        model.loadSelection(preservingThread:true,preservingViewport:true)
        for _ in 0..<500 where model.loadingHistory { try await Task.sleep(nanoseconds:1_000_000) }
        XCTAssertFalse(model.loadingHistory);XCTAssertFalse(model.loadingThread)
        XCTAssertEqual(model.nativeThreadViewportToken,token)
        XCTAssertEqual(model.replies.map(\.id),Array(31...91).filter { $0 != 49 })
        XCTAssertTrue(model.canLoadOlderReplies);XCTAssertFalse(model.threadViewingContext)
        XCTAssertEqual(model.draft,"Unsent main");XCTAssertEqual(model.replyDraft,"Unsent thread")
        XCTAssertEqual(ThreadHistoryStub.remainingPages,0)
    }

    func testContextRefreshReconcilesOnlyReturnedCoverageWithoutJumpingToLatest() async throws {
        let (model,root) = try await setup(pages:[(Array(30...61),0),(Array(60...90),0),([90,91],0),(Array(45...75).filter { $0 != 60 },0),([90,91],0),([999],0)])
        await model.openThread(root,around:60)
        await model.loadNewerReplies()
        let token = model.nativeThreadViewportToken
        model.noteThreadViewport(postID:60,atBottom:false,token:token,account:model.accountGeneration,channelID:23,rootID:1)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertTrue(model.threadViewingContext);XCTAssertEqual(model.nativeThreadViewportToken,token)
        XCTAssertEqual(model.nativeThreadScrollPostID,60)
        XCTAssertEqual(model.replies.map(\.id),Array(30...90).filter { $0 != 60 })
        XCTAssertTrue(model.canLoadOlderReplies);XCTAssertEqual(ThreadHistoryStub.remainingPages,1)
    }

    func testRefreshAtLatestDropsOlderPagesItDidNotCheckAndLoadsThemAgain() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0),(Array(31...61),0),(Array(62...91),0),(Array(32...61),0)])
        await model.openThread(root);await model.loadOlderReplies()
        let token = model.nativeThreadViewportToken
        model.noteThreadViewport(postID:88,atBottom:true,token:token,account:model.accountGeneration,channelID:23,rootID:1)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id),Array(62...91));XCTAssertEqual(model.nativeThreadViewportToken,token)
        XCTAssertTrue(model.canLoadOlderReplies)
        await model.loadOlderReplies()
        XCTAssertEqual(model.replies.map(\.id),Array(32...91))
    }

    func testShortLatestRefreshRemovesDeletedBoundaryRepliesAndEstablishesExhaustion() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0),([70,71],0)])
        await model.openThread(root)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id),[70,71]);XCTAssertFalse(model.canLoadOlderReplies)
    }

    func testReconnectBridgesMoreThanOneMissedPageBeforePublishingTheNewTail() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0),(Array(162...191),0),
            (Array(132...162),0),(Array(102...132),0),(Array(72...102),0)])
        await model.openThread(root);let token = model.nativeThreadViewportToken
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id),Array(61...191));XCTAssertEqual(model.nativeThreadViewportToken,token)
        XCTAssertTrue(model.canLoadOlderReplies);XCTAssertEqual(ThreadHistoryStub.remainingPages,0)
    }

    func testShortBridgeEstablishesEntireThreadAndRemovesDeletedCachedPrefix() async throws {
        let (model,root) = try await setup(pages:[([10],0),(Array(100...129),0),([20,100],0)])
        await model.openThread(root);await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id),[20]+Array(100...129));XCTAssertFalse(model.canLoadOlderReplies)
    }

    func testBridgeRequestBoundLeavesExistingHistoryIntactInsteadOfPublishingAHole() async throws {
        var pages:[([Int64],TimeInterval)] = [(Array(11...40),0),(Array(1000...1029),0)]
        for step in 0..<10 {
            let start = Int64(970-step*30),end = Int64(1000-step*30)
            pages.append((Array(start...end),0))
        }
        // The bound is followed by one read around the last known reply, and the rest is left to the button.
        pages.append((Array(25...55),0));pages.append(([9999],0))
        let (model,root) = try await setup(pages:pages)
        await model.openThread(root);await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id),Array(11...55));XCTAssertNil(model.error)
        XCTAssertTrue(model.threadViewingContext);XCTAssertTrue(model.canLoadNewerReplies)
        XCTAssertEqual(ThreadHistoryStub.remainingPages,1);XCTAssertFalse(model.loadingThread)
    }

    func testRefreshOfPreviouslyEmptyThreadCanDiscoverEarlierPages() async throws {
        let (model,root) = try await setup(pages:[([],0),(Array(61...90),0)])
        await model.openThread(root);XCTAssertFalse(model.canLoadOlderReplies)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id),Array(61...90));XCTAssertTrue(model.canLoadOlderReplies)
    }

    func testSecondRefreshSupersedesDelayedSameThreadResponseWithoutChangingViewportTicket() async throws {
        let (model,root) = try await setup(pages:[([100],0),([101],0.06),([102],0)])
        await model.openThread(root);let token = model.nativeThreadViewportToken
        let started = expectation(description:"First refresh requested")
        ThreadHistoryStub.whenFirstPageRequested { started.fulfill() }
        let first = Task { await model.refreshOpenThreadPreservingReader() }
        await fulfillment(of:[started],timeout:1)
        await model.refreshOpenThreadPreservingReader();await first.value
        XCTAssertEqual(model.replies.map(\.id),[102]);XCTAssertEqual(model.nativeThreadViewportToken,token)
        XCTAssertFalse(model.loadingThread)
    }

    func testExplicitReopenAndCloseRejectDelayedPreservingRefresh() async throws {
        for close in [false,true] {
            let (model,root) = try await setup(pages:[([100],0),([101],0.04),([200],0)])
            await model.openThread(root)
            let started = expectation(description:"Preserving refresh started")
            ThreadHistoryStub.whenFirstPageRequested { started.fulfill() }
            let old = Task { await model.refreshOpenThreadPreservingReader() }
            await fulfillment(of:[started],timeout:1)
            if close { model.closeThread() } else { await model.openThread(root) }
            await old.value
            XCTAssertEqual(model.replies.map(\.id),close ? [] : [200]);XCTAssertFalse(model.loadingThread)
            XCTAssertEqual(model.threadRoot?.id,close ? nil : 1)
        }
    }

    func testPermissionLossAndAccountResetRejectDelayedRefresh() async throws {
        for reset in [false,true] {
            let (model,root) = try await setup(pages:[([100],0),([101],0.04)])
            await model.openThread(root)
            let started = expectation(description:"Refresh before scope loss")
            ThreadHistoryStub.whenFirstPageRequested { started.fulfill() }
            let old = Task { await model.refreshOpenThreadPreservingReader() }
            await fulfillment(of:[started],timeout:1)
            if reset { model.signOutLocally() } else { model.channels = [] }
            await old.value
            XCTAssertFalse(model.replies.contains(where:{ $0.id == 101 }))
            XCTAssertFalse(model.loadingThread)
        }
    }

    func testLateOlderPageCannotLandAfterPreservingRefreshHasFinished() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0),(Array(31...61),0.06),(Array(62...91),0)])
        await model.openThread(root)
        let started = expectation(description:"Older page in flight")
        ThreadHistoryStub.whenFirstPageRequested { started.fulfill() }
        let old = Task { await model.loadOlderReplies() }
        await fulfillment(of:[started],timeout:1)
        await model.refreshOpenThreadPreservingReader();await old.value
        XCTAssertEqual(model.replies.map(\.id),Array(61...91));XCTAssertFalse(model.loadingThread)
    }

    func testInvalidLateLatestWindowDoesNotDiscardExistingReplies() async throws {
        let (model,root) = try await setup(pages:[([100],0),([101,101],0)])
        await model.openThread(root);let token = model.nativeThreadViewportToken
        await model.refreshOpenThreadPreservingReader()
        XCTAssertEqual(model.replies.map(\.id),[100]);XCTAssertEqual(model.nativeThreadViewportToken,token)
        XCTAssertNotNil(model.error);XCTAssertFalse(model.loadingThread)
    }

    func testThreadViewportRejectsOldTicketAndForeignScopeWithoutChangingRefreshAnchor() async throws {
        let (model,root) = try await setup(pages:[(Array(61...76),0),(Array(70...80),0),([999],0)])
        let old = model.nativeThreadViewportToken;await model.openThread(root,around:75)
        for (token,account,channel,rootID,id) in [
            (old,model.accountGeneration,Int64(23),Int64(1),Int64(80)),
            (model.nativeThreadViewportToken,model.accountGeneration+1,23,1,80),
            (model.nativeThreadViewportToken,model.accountGeneration,24,1,80),
            (model.nativeThreadViewportToken,model.accountGeneration,23,2,80),
            (model.nativeThreadViewportToken,model.accountGeneration,23,1,999)] {
            model.noteThreadViewport(postID:id,atBottom:true,token:token,account:account,channelID:channel,rootID:rootID)
        }
        await model.refreshOpenThreadPreservingReader()
        XCTAssertFalse(model.threadViewingContext,"The refresh around 75 reached the last reply");XCTAssertEqual(ThreadHistoryStub.remainingPages,1)
        XCTAssertEqual(model.replies.map(\.id),Array(61...80))
    }

    func testEarlierPagesPreserveCurrentRepliesAndExcludeRootAndOverlappingCursor() async throws {
        let (model, root) = try await setup(pages: [
            (Array(61...90), 0), ([1] + Array(31...61), 0), ([1, 29, 30, 31], 0)
        ])
        await model.openThread(root)
        XCTAssertTrue(model.canLoadOlderReplies)
        await model.loadOlderReplies()
        XCTAssertEqual(model.replies.map(\.id), Array(31...90))
        await model.loadOlderReplies()
        XCTAssertEqual(model.replies.map(\.id), Array(29...90))
        XCTAssertFalse(model.canLoadOlderReplies)
        XCTAssertFalse(model.loadingThread)
    }

    func testEarlierPagingCrossesConfirmedDeletionsAndFindsRemainingHistory() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0)])
        defer { model.signOutLocally() }
        await model.openThread(root)
        let reader = model.nativeThreadViewportToken
        for id: Int64 in 31...60 {
            model.handleLiveEvent(.init(name:"client.post.delete",payload:.object(["channel_id":.integer(23),"post_id":.integer(id)])))
        }
        await model.refreshThreadCollectionChannels()
        ThreadHistoryStub.configure(try [Array(31...61),[29,30,31]].map { ids in
            (try JSONSerialization.data(withJSONObject:["success":true,"data":["posts":ids.map { post(Int64($0)) }]]),0)
        })
        await model.loadOlderReplies()
        XCTAssertEqual(model.replies.map(\.id),[29,30] + Array(61...90))
        XCTAssertEqual(ThreadHistoryStub.requests.compactMap { $0["post_id"] },["61","31"])
        XCTAssertFalse(model.canLoadOlderReplies)
        XCTAssertEqual(model.nativeThreadViewportToken,reader)
    }

    func testEarlierPagingRetriesFromDeletedPageAfterAllDisplayedRepliesDisappear() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0)])
        defer { model.signOutLocally() }
        await model.openThread(root)
        model.replyDraft = "Unsent reply"
        let reader = model.nativeThreadViewportToken
        for id: Int64 in 31...90 {
            model.handleLiveEvent(.init(name:"client.post.delete",payload:.object(["channel_id":.integer(23),"post_id":.integer(id)])))
        }
        await model.refreshThreadCollectionChannels()
        func page(_ ids: [Int64]) throws -> Data {
            try JSONSerialization.data(withJSONObject:["success":true,"data":["posts":ids.map(post)]])
        }
        ThreadHistoryStub.configure(try [(page(Array(61...90)),0),(page(Array(31...61)),0),(Data(),0),(page([29,30,31]),0)])
        await model.refreshOpenThreadPreservingReader()
        XCTAssertTrue(model.replies.isEmpty)
        XCTAssertTrue(model.canLoadOlderReplies)
        XCTAssertFalse(model.showsEmptyThread)
        await model.loadOlderReplies()
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.canLoadOlderReplies)
        await model.loadOlderReplies()
        XCTAssertEqual(ThreadHistoryStub.requests.compactMap { $0["post_id"] },["61","31","31"])
        XCTAssertEqual(model.replies.map(\.id),[29,30])
        XCTAssertFalse(model.canLoadOlderReplies)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.nativeThreadViewportToken,reader)
        XCTAssertEqual(model.replyDraft,"Unsent reply")
    }

    func testOlderReplyReadCannotPublishAfterLosingChannelAccess() async throws {
        let (model,root) = try await setup(pages:[(Array(61...90),0),([59,60,61],0.04)])
        defer { model.signOutLocally() }
        await model.openThread(root)
        let began = expectation(description:"Earlier page requested")
        ThreadHistoryStub.whenFirstPageRequested { began.fulfill() }
        let pending = Task { await model.loadOlderReplies() }
        await fulfillment(of:[began],timeout:1)
        model.channels = []
        await pending.value
        XCTAssertEqual(model.replies.map(\.id),Array(61...90))
        XCTAssertFalse(model.loadingThread)
        let reads = ThreadHistoryStub.requests.count
        await model.loadOlderReplies()
        XCTAssertEqual(ThreadHistoryStub.requests.count,reads)
    }

    func testOpeningAtLastReplyCountsOnlyPredecessorsAndSkipsExhaustedReads() async throws {
        // The server echoed the root and the cursor alongside 29 predecessors.
        let (model,root) = try await setup(pages:[([1] + Array(61...90),0)])
        await model.openThread(root,around:90)
        XCTAssertEqual(ThreadHistoryStub.requests.last?["next_count"], "1")
        XCTAssertEqual(model.replies.map(\.id), Array(61...90))
        XCTAssertFalse(model.canLoadOlderReplies)
        XCTAssertFalse(model.canLoadNewerReplies)
        let reads = ThreadHistoryStub.requests.count
        await model.loadOlderReplies()
        await model.loadNewerReplies()
        XCTAssertEqual(ThreadHistoryStub.requests.count, reads)
        XCTAssertEqual(model.nativeThreadScrollPostID,90)
    }

    func testFullForwardPageChecksBeyondLastReplyBeforeOfferingAnotherPage() async throws {
        let (model,root) = try await setup(pages:[([89,90,91],0),(Array(90...120),0),([120],0)])
        await model.openThread(root,around:90)
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),Array(89...120))
        XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertEqual(ThreadHistoryStub.requests.last?["post_id"],"120")
        XCTAssertEqual(ThreadHistoryStub.requests.last?["next_count"],"1")
        XCTAssertEqual(ThreadHistoryStub.remainingPages,0)
    }

    func testReconnectFromOlderReadingPositionChecksBeyondTheRetainedTail() async throws {
        let (model,root) = try await setup(pages:[
            (Array(60...91),0),(Array(90...120),0),([120,121],0),
            (Array(60...90),0),([120,121],0),([120,121],0)
        ])
        await model.openThread(root,around:90)
        await model.loadNewerReplies()
        let reader = model.nativeThreadViewportToken
        model.noteThreadViewport(postID:75,atBottom:false,token:reader,account:model.accountGeneration,channelID:23,rootID:1)
        await model.refreshOpenThreadPreservingReader()
        XCTAssertTrue(model.canLoadNewerReplies);XCTAssertTrue(model.threadViewingContext)
        XCTAssertEqual(ThreadHistoryStub.requests.last?["post_id"],"120")
        XCTAssertEqual(model.replies.last?.id,120)
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),Array(60...121))
        XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertEqual(model.nativeThreadViewportToken,reader)
    }

    func testForwardPagingSkipsDeletedWindowAndStillFindsNextVisibleReply() async throws {
        let (model,root) = try await setup(pages:[([89,90,91],0)])
        defer { model.signOutLocally() }
        await model.openThread(root,around:90)
        let removed = (91...120).map { id -> [String:Any] in
            model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id":.integer(23), "post_id":.integer(Int64(id))])))
            return post(Int64(id))
        }
        let pages = [[post(90)] + removed, [post(121)], [post(120),post(121)]]
        ThreadHistoryStub.configure(try pages.map { rows in
            (try JSONSerialization.data(withJSONObject:["success":true,"data":["posts":rows]]),0)
        })
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),[89,90,121])
        XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertEqual(ThreadHistoryStub.remainingPages,0)
    }

    func testMissingFirstTargetShowsNextNeighbourWithoutOfferingAnEmptyForwardPage() async throws {
        let (model,root) = try await setup(pages:[([91],0),([91],0),([],0)])
        await model.openThread(root,around:90)
        XCTAssertEqual(model.replies.map(\.id),[91])
        XCTAssertEqual(model.threadContextIssue,.unavailable)
        XCTAssertEqual(model.nativeThreadScrollPostID,91)
        XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertFalse(model.canLoadOlderReplies)
    }

    func testNewerPageCountsOnlySuccessorsAndKeepsLookaheadAvailableOnce() async throws {
        let (model,root) = try await setup(pages:[([89,90,91],0),([1] + Array(90...119),0)])
        await model.openThread(root,around:90)
        XCTAssertEqual(model.replies.map(\.id),[89,90])
        XCTAssertTrue(model.canLoadNewerReplies)
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),Array(89...119))
        XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertEqual(model.nativeThreadScrollPostID,90)
    }

    func testContextNewerPagesUseLastReplyCursorAndRetainReaderScopeUntilExplicitLatest() async throws {
        let (model,root) = try await setup(pages:[(Array(61...91),0),(Array(90...120),0),([120,121],0),([120,121],0),([500],0)])
        await model.openThread(root,around:90);let token = model.nativeThreadViewportToken
        model.noteThreadViewport(postID:70,atBottom:false,token:token,account:model.accountGeneration,channelID:23,rootID:1)
        model.draft = "Unsent main forward paging";model.replyDraft = "Unsent reply forward paging"
        XCTAssertTrue(model.canLoadNewerReplies)
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),Array(61...120));XCTAssertTrue(model.canLoadNewerReplies)
        let first = try XCTUnwrap(ThreadHistoryStub.requests.dropLast().last)
        XCTAssertEqual(ThreadHistoryStub.requests.last?["next_count"],"1")
        XCTAssertEqual(first["post_id"],"90");XCTAssertEqual(first["thread_id"],"1")
        XCTAssertEqual(first["prev_count"],"0");XCTAssertEqual(first["next_count"],"30")
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),Array(61...121));XCTAssertFalse(model.canLoadNewerReplies)
        XCTAssertEqual(ThreadHistoryStub.requests.last?["post_id"],"120")
        XCTAssertFalse(model.threadViewingContext,"The last reply is loaded, so this is the latest page");XCTAssertEqual(model.nativeThreadViewportToken,token)
        XCTAssertEqual(model.draft,"Unsent main forward paging");XCTAssertEqual(model.replyDraft,"Unsent reply forward paging")
        let owner = UUID()
        model.beginMessageEditing(owner: owner, post: try XCTUnwrap(model.replies.first))
        let requestCount = ThreadHistoryStub.requests.count
        await model.openThread(root)
        XCTAssertEqual(ThreadHistoryStub.requests.count, requestCount)
        XCTAssertEqual(model.activeMessageEditor, owner)
        XCTAssertEqual(model.nativeThreadViewportToken, token)
        XCTAssertEqual(model.replies.map(\.id), Array(61...121))
        model.endMessageEditing(owner: owner)
        await model.openThread(root)
        XCTAssertFalse(model.canLoadNewerReplies);XCTAssertFalse(model.threadViewingContext)
        XCTAssertNotEqual(model.nativeThreadViewportToken,token);XCTAssertEqual(model.replies.map(\.id),[500])
    }

    func testNewerBoundaryOnlyPageExhaustsWithoutRepeatingOrAddingTheCursor() async throws {
        let (model,root) = try await setup(pages:[([89,90,91],0),([90],0),([999],0)])
        await model.openThread(root,around:90);await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),[89,90]);XCTAssertFalse(model.canLoadNewerReplies)
        await model.loadNewerReplies();XCTAssertEqual(ThreadHistoryStub.remainingPages,1)
        model.closeThread();XCTAssertFalse(model.canLoadNewerReplies)
    }

    func testLateNewerPageCannotPublishAfterCloseReopenOrPermissionLoss() async throws {
        for change in 0..<3 {
            let (model,root) = try await setup(pages:[([89,90,91],0),([90,91],0.04),([200],0)])
            await model.openThread(root,around:90)
            let began = expectation(description:"Newer replies held")
            ThreadHistoryStub.whenFirstPageRequested { began.fulfill() }
            let pending = Task { await model.loadNewerReplies() };await fulfillment(of:[began],timeout:1)
            if change == 0 { model.closeThread() }
            else if change == 1 { await model.openThread(root) }
            else { model.channels = [] }
            await pending.value
            XCTAssertFalse(model.replies.contains(where:{ $0.id == 91 }));XCTAssertFalse(model.loadingThread)
            if change == 1 { XCTAssertEqual(model.replies.map(\.id),[200]) }
        }
    }

    func testPreservingRefreshRetiresInFlightForwardPageWithoutChangingContextTicket() async throws {
        let (model,root) = try await setup(pages:[([89,90,91],0),([90,1000],0.05),(Array(80...100),0)])
        await model.openThread(root,around:90);let token = model.nativeThreadViewportToken
        let began = expectation(description:"Forward page before reconnect")
        ThreadHistoryStub.whenFirstPageRequested { began.fulfill() }
        let pending = Task { await model.loadNewerReplies() };await fulfillment(of:[began],timeout:1)
        await model.refreshOpenThreadPreservingReader();await pending.value
        XCTAssertEqual(model.replies.map(\.id),Array(80...100));XCTAssertFalse(model.replies.contains(where:{ $0.id == 1000 }))
        XCTAssertEqual(model.nativeThreadViewportToken,token);XCTAssertFalse(model.threadViewingContext)
        XCTAssertFalse(model.canLoadNewerReplies);XCTAssertFalse(model.loadingThread)
    }

    func testInvalidForwardThreadMembershipLeavesContextAndRetryAvailable() async throws {
        let (model,root) = try await setup(pages:[([89,90,91],0)])
        await model.openThread(root,around:90)
        var invalid = post(91);invalid["thread_id"] = 999
        ThreadHistoryStub.configure([(try JSONSerialization.data(withJSONObject:["success":true,"data":["posts":[invalid]]]),0)])
        await model.loadNewerReplies()
        XCTAssertEqual(model.replies.map(\.id),[89,90]);XCTAssertTrue(model.canLoadNewerReplies)
        XCTAssertTrue(model.threadViewingContext);XCTAssertNotNil(model.error);XCTAssertFalse(model.loadingThread)
    }

    func testSlowOldRequestCannotOverwriteReopenedSameThread() async throws {
        let (model, root) = try await setup(pages: [([100], 0.08), ([900], 0)])
        let started = expectation(description: "First thread request has reached the server")
        ThreadHistoryStub.whenFirstPageRequested { started.fulfill() }
        let old = Task { await model.openThread(root) }
        await fulfillment(of: [started], timeout: 1)
        await model.openThread(root)
        await old.value
        XCTAssertEqual(model.replies.map(\.id), [900])
        XCTAssertFalse(model.loadingThread)
    }

    func testClosingThreadRejectsItsLateHistoryResponse() async throws {
        let (model, root) = try await setup(pages: [([100], 0.05)])
        let started = expectation(description: "Thread request has reached the server")
        ThreadHistoryStub.whenFirstPageRequested { started.fulfill() }
        let pending = Task { await model.openThread(root) }
        await fulfillment(of: [started], timeout: 1)
        model.closeThread()
        await pending.value
        XCTAssertNil(model.threadRoot)
        XCTAssertTrue(model.replies.isEmpty)
        XCTAssertFalse(model.loadingThread)
    }
}

private final class ThreadHistoryStub: URLProtocol {
    private static let lock = NSLock()
    private static var pages: [(Data, TimeInterval)] = []
    static let joinedChannels = Data(#"{"success":true,"data":{"channels":[{"channel_id":23,"name":"Synthetic","type":"private","encrypted":false,"unread":0,"is_joined":true},{"channel_id":24,"name":"Other","type":"private","encrypted":false,"unread":0,"is_joined":true}]}}"#.utf8)
    private static var firstMembershipResponse: (Data, TimeInterval)?
    private static var membershipReadCount = 0
    static var membershipReads: Int { lock.lock();defer { lock.unlock() };return membershipReadCount }
    static func setFirstMembershipResponse(_ data: Data, delay: TimeInterval = 0) {
        lock.lock();defer { lock.unlock() };firstMembershipResponse = (data,delay)
    }
    private static var onFirstPage: (() -> Void)?
    private static var capturedRequests:[[String:String]] = []
    static var requests:[[String:String]] { lock.lock();defer { lock.unlock() };return capturedRequests }
    static func configure(_ values: [(Data, TimeInterval)]) {
        lock.lock(); defer { lock.unlock() }; pages = values; onFirstPage = nil;capturedRequests = [];firstMembershipResponse = nil;membershipReadCount = 0
    }
    static func whenFirstPageRequested(_ callback: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }; onFirstPage = callback
    }
    static var remainingPages:Int { lock.lock();defer { lock.unlock() };return pages.count }
    private static func next() -> (Data, TimeInterval) {
        lock.lock()
        let callback = onFirstPage; onFirstPage = nil
        let result = pages.isEmpty ? (Data(#"{"success":true,"data":{"posts":[]}}"#.utf8), 0) : pages.removeFirst()
        lock.unlock()
        callback?()
        return result
    }
    private var delivery: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let value: (Data, TimeInterval)
        if request.url!.path.contains("SYNO.API.Info") {
            value = (Data(#"{"success":true,"data":{"SYNO.Chat.Post":{"path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"},"SYNO.Chat.Channel":{"path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"}}}"#.utf8), 0)
        } else if request.url?.lastPathComponent == "SYNO.Chat.Channel" {
            Self.lock.lock();Self.membershipReadCount += 1
            value = Self.firstMembershipResponse ?? (Self.joinedChannels,0)
            Self.firstMembershipResponse = nil;Self.lock.unlock()
        } else {
            var data = request.httpBody ?? Data()
            if data.isEmpty,let stream = request.httpBodyStream {
                stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:2048)
                while stream.hasBytesAvailable { let count = stream.read(&buffer,maxLength:buffer.count);if count <= 0 { break };data.append(contentsOf:buffer.prefix(count)) }
            }
            var parts = URLComponents();parts.percentEncodedQuery = String(decoding:data,as:UTF8.self)
            let fields = Dictionary((parts.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last })
            Self.lock.lock();Self.capturedRequests.append(fields);Self.lock.unlock()
            value = Self.next()
        }
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.client?.urlProtocol(self, didReceive: HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: value.0)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        delivery = task
        DispatchQueue.global().asyncAfter(deadline: .now() + value.1, execute: task)
    }
    override func stopLoading() { delivery?.cancel() }
}
