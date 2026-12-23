import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatExplicitReconnectTests:XCTestCase {
    private var sockets:[ExplicitReconnectSocket] = []
    private func model(manifestFails:Bool = false) async throws -> NativeChatPreviewModel {
        ExplicitReconnectProtocol.manifestFails = manifestFails
        ExplicitReconnectProtocol.bootstrapReads = 0
        let model = NativeChatPreviewModel(restoreNotificationPreference:false,makeClient:{ session in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ExplicitReconnectProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config),
                                     makeAttachmentNetwork: { URLSession(configuration: config) })
        },makeLiveConnection:{ session,version in
            ChatLiveConnection(session:session,version:version,makeSocket:{ _ in
                let socket = ExplicitReconnectSocket(id:"socket-\(self.sockets.count)")
                self.sockets.append(socket)
                return socket
            })
        },notificationDefaults:nil)
        await model.connect(using:.init(session:.init(baseURL:URL(string:"https://explicit-reconnect.invalid")!,sid:"synthetic",synoToken:"synthetic"),username:"synthetic",importedFromOfficialApp:false))
        XCTAssertTrue(model.connected)
        if !manifestFails { try await waitLive(model) }
        model.selection = 93
        model.loadSelection();await model.historyTask?.value
        XCTAssertEqual(model.posts.map(\.id),[100])
        addTeardownBlock { @MainActor in model.signOutLocally();self.sockets = [] }
        return model
    }
    private func waitLive(_ model:NativeChatPreviewModel) async throws {
        for _ in 0..<100 {
            if model.liveStatus == .live { await model.historyTask?.value;return }
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTFail("Socket did not initialize")
    }
    private func exercise(manifestFails:Bool) async throws {
        let model = try await model(manifestFails:manifestFails)
        let root = try XCTUnwrap(model.posts.first)
        await model.openThread(root)
        model.draft = "Exact unsent main\nCafé 🟣"
        model.replyDraft = "Exact unsent reply\nCafé 🟣"
        let token = model.historyViewportToken,threadToken = model.nativeThreadViewportToken,generation = model.accountGeneration
        model.noteTimelineViewport(postID:100,atBottom:false,token:token,account:generation,channelID:93)
        let reads = ExplicitReconnectProtocol.bootstrapReads
        ExplicitReconnectProtocol.manifestFails = false
        let previous = sockets.first
        await model.reconnect()
        try await waitLive(model)
        XCTAssertEqual(model.selection,93)
        XCTAssertEqual(model.threadRoot?.id,100)
        XCTAssertEqual(model.historyViewportToken,token)
        XCTAssertEqual(model.nativeThreadViewportToken,threadToken)
        XCTAssertEqual(model.accountGeneration,generation)
        XCTAssertEqual(model.draft,"Exact unsent main\nCafé 🟣")
        XCTAssertEqual(model.replyDraft,"Exact unsent reply\nCafé 🟣")
        XCTAssertEqual(ExplicitReconnectProtocol.bootstrapReads,reads,"Reconnect must not repeat account bootstrap")
        XCTAssertEqual(sockets.count,manifestFails ? 1 : 2)
        if let previous { XCTAssertTrue(previous.cancelled) }
        XCTAssertNil(model.error)
    }
    func testExplicitReconnectKeepsReadersAndDraftsWithReplacementSocket() async throws { try await exercise(manifestFails:false) }
    func testRetryAfterManifestFailurePreservesConnectedReaders() async throws { try await exercise(manifestFails:true) }
    func testReconnectRefreshesAProfileDeletedWhileOffline() async throws {
        var peer: [String: Any] = ["user_id": 6, "username": "peer", "nickname": "Peer", "type": "human", "human_type": "dsm"]
        ExplicitReconnectProtocol.extraUsers = [peer]
        defer { ExplicitReconnectProtocol.extraUsers = [] }
        let model = try await model(manifestFails: true)
        XCTAssertEqual(model.directory.first { $0.user_id == 6 }?.canViewProfile, true)
        model.draft = "Unsent on reconnect"
        peer["deleted"] = true
        ExplicitReconnectProtocol.extraUsers = [peer]
        ExplicitReconnectProtocol.manifestFails = false
        await model.reconnect()
        try await waitLive(model)
        for _ in 0..<100 where model.directory.first(where: { $0.user_id == 6 })?.deleted != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        let refreshed = try XCTUnwrap(model.directory.first { $0.user_id == 6 })
        XCTAssertEqual(refreshed.deleted, true)
        XCTAssertFalse(refreshed.canViewProfile)
        XCTAssertEqual(model.draft, "Unsent on reconnect")
        XCTAssertEqual(model.selection, 93)
    }
    func testFirstWindowAppearanceReconnectsWithoutReplacingTheOpenReader() async throws {
        let model = try await model(manifestFails: true)
        let root = try XCTUnwrap(model.posts.first)
        await model.openThread(root)
        model.draft = "Unsent conversation draft"
        model.replyDraft = "Unsent reply draft"
        let generation = model.accountGeneration
        let mainReader = model.historyViewportToken
        let threadReader = model.nativeThreadViewportToken
        let initialReads = ExplicitReconnectProtocol.bootstrapReads
        ExplicitReconnectProtocol.manifestFails = false

        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1060, height: 760),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await waitLive(model)

        XCTAssertEqual(ExplicitReconnectProtocol.bootstrapReads, initialReads)
        XCTAssertEqual(model.accountGeneration, generation)
        XCTAssertEqual(model.selection, root.channel_id)
        XCTAssertEqual(model.threadRoot?.id, root.id)
        XCTAssertEqual(model.historyViewportToken, mainReader)
        XCTAssertEqual(model.nativeThreadViewportToken, threadReader)
        XCTAssertEqual(model.draft, "Unsent conversation draft")
        XCTAssertEqual(model.replyDraft, "Unsent reply draft")
    }

    func testActualReconnectKeepsLatestChosenAfterAnOfflineNotificationClick() async throws {
        let model = try await model(manifestFails:true)
        let scope = try XCTUnwrap(model.notificationRouting.activeScope)
        let click = try XCTUnwrap(ChatNotificationDestination(userInfo:["nativeAccountScope":scope,"nativeChannelID":"93","nativePostID":"100"]))
        model.receiveNotification(click)
        model.draft = "Unsent while offline"
        model.loadSelection(returningToLatest:true)
        await model.historyTask?.value
        ExplicitReconnectProtocol.manifestFails = false
        await model.reconnect()
        try await waitLive(model)
        XCTAssertEqual(sockets.count,1)
        XCTAssertEqual(model.selection,93)
        XCTAssertEqual(model.posts.map(\.id),[100])
        XCTAssertFalse(model.viewingMessageContext)
        XCTAssertEqual(model.draft,"Unsent while offline")
    }

    func testSendingOrConnectingDoesNotRestartSocket() async throws {
        let model = try await model()
        model.sending = true;await model.reconnect();XCTAssertEqual(sockets.count,1)
        model.sending = false;model.connecting = true;await model.reconnect();XCTAssertEqual(sockets.count,1)
        model.connecting = false
    }

    func testLeavingASelectedChannelRetiresItsComposerActionsAndKeepsDrafts() async throws {
        let model = try await model()
        let joined = try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":93,"name":"Synthetic","type":"public","is_joined":true,"encrypted":false,"unread":0}"#.utf8))
        model.channels = [joined]
        let root = try XCTUnwrap(model.posts.first)
        await model.openThread(root)
        model.draft = "Unsent conversation text"
        model.replyDraft = "Unsent reply"
        await model.stickers.load()
        let sticker = try XCTUnwrap(model.stickerDestination(inThread: false))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("example".utf8).write(to: file)
        defer {
            try? FileManager.default.removeItem(at: file)
            ExplicitReconnectProtocol.onCreate = nil
            ExplicitReconnectProtocol.onUpload = nil
        }
        model.stageAttachments([file])
        XCTAssertNotNil(model.attachmentBatch)
        let left = try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":93,"name":"Synthetic","type":"public","is_joined":false,"encrypted":false,"unread":0}"#.utf8))
        model.channels = [left]
        var writes = 0
        ExplicitReconnectProtocol.onCreate = { request, _ in writes += 1; request.finish(["success": false]) }
        ExplicitReconnectProtocol.onUpload = { request in writes += 1; request.finish(["success": false]) }
        XCTAssertNil(model.attachmentBatch)
        model.sendAttachmentBatch()
        for _ in 0..<100 where model.uploading { try await Task.sleep(for: .milliseconds(10)) }
        model.dismissAttachmentBatch()
        XCTAssertFalse(model.canSend)
        XCTAssertFalse(model.canReply)
        XCTAssertNil(model.stickerDestination(inThread: false))
        XCTAssertFalse(model.canReceiveConversationFileDrop())
        await model.send()
        await model.sendReply()
        await model.sendSticker("dog_01", to: sticker)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(model.draft, "Unsent conversation text")
        XCTAssertEqual(model.threadDrafts[root.id], "Unsent reply")
        XCTAssertTrue(model.canPreviewDiscoveredChannel(left))
        model.channels = [joined]
        model.loadSelection()
        await model.historyTask?.value
        await model.openThread(root)
        XCTAssertTrue(model.canSend)
        XCTAssertTrue(model.canReply)
    }

    func testConfirmedSendAfterLeavingCannotRestoreHistoryOrReplaceANewerDraft() async throws {
        let model = try await model()
        let joined = try XCTUnwrap(model.selectedChannel)
        let left = try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":93,"name":"Synthetic","type":"open","is_joined":false,"encrypted":false,"unread":0}"#.utf8))
        defer { ExplicitReconnectProtocol.onCreate = nil }
        for reply in [false, true] {
            model.channels = [joined]
            model.loadSelection()
            await model.historyTask?.value
            let root = try XCTUnwrap(model.posts.first)
            if reply { await model.openThread(root); model.replyDraft = "Submitted" }
            else { model.draft = "Submitted" }
            let started = expectation(description: "Create reached the local server")
            var held: ExplicitReconnectProtocol?
            ExplicitReconnectProtocol.onCreate = { request, _ in held = request; started.fulfill() }
            let send = Task { if reply { await model.sendReply() } else { await model.send() } }
            await fulfillment(of: [started], timeout: 2)
            if reply { model.replyDraft = "New draft" } else { model.draft = "New draft" }
            model.channels = [left]
            try XCTUnwrap(held).finish(["success": true, "data": ["post_id": 200, "channel_id": 93, "thread_id": reply ? root.id : 0,
                "creator_id": 10, "type": "normal", "message": "Submitted", "create_at": 200]])
            await send.value
            XCTAssertTrue(model.posts.isEmpty)
            XCTAssertTrue(model.replies.isEmpty)
            XCTAssertNil(model.threadRoot)
            XCTAssertEqual(reply ? model.threadDrafts[root.id] : model.draft, "New draft")
        }
    }

    func testStickerChoiceKeepsTheDestinationWhereItsPickerOpened() async throws {
        let model = try await model()
        let root = try XCTUnwrap(model.posts.first)
        let newRoot = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":101,"channel_id":93,"creator_id":10,"message":"Other thread","type":"normal","create_at":101}"#.utf8))
        let other = try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":94,"name":"Other","type":"open","is_joined":true,"encrypted":false,"unread":0}"#.utf8))
        model.channels.append(other)
        await model.stickers.load()
        XCTAssertTrue(model.stickers.contains("dog_01"))
        var routes: [[Int64]] = []
        ExplicitReconnectProtocol.onCreate = { request, fields in
            guard let channel = Int64(fields["channel_id"] ?? ""), let thread = Int64(fields["thread_id"] ?? "") else {
                XCTFail("Missing sticker destination")
                request.finish(["success": false])
                return
            }
            routes.append([channel, thread])
            request.finish(["success": true, "data": ["post_id": 500 + routes.count, "channel_id": channel, "thread_id": thread,
                "creator_id": 10, "message": ":dog_01:", "type": "sticker", "create_at": 101]])
        }
        defer { ExplicitReconnectProtocol.onCreate = nil }
        for reply in [false, true] {
            model.selection = root.channel_id
            model.posts = [root, newRoot]
            model.threadRoot = reply ? root : nil
            model.draft = "Conversation draft"
            if reply { model.replyDraft = "Reply draft" }
            let destination = try XCTUnwrap(model.stickerDestination(inThread: reply))
            let before = routes.count
            await model.sendSticker("dog_01", to: destination)
            XCTAssertEqual(routes.count, before + 1)
            XCTAssertEqual(routes.last, [root.channel_id, reply ? root.id : 0])
            XCTAssertFalse(model.needsDeliveryCheck)
            let pending = Task { await model.sendSticker("dog_01", to: destination) }
            if reply { model.threadRoot = newRoot } else { model.selection = other.id }
            XCTAssertNotEqual(model.stickerDestination(inThread: reply), destination)
            await pending.value
            XCTAssertEqual(routes.count, before + 1)
            XCTAssertNil(model.error)
            model.selection = root.channel_id
            XCTAssertEqual(model.draft, "Conversation draft")
            if reply { model.threadRoot = root; XCTAssertEqual(model.replyDraft, "Reply draft") }
        }
    }

    func testMessageAndAttachmentReceiptsClearOnlyTheExactSubmittedDraft() async throws {
        let model = try await model()
        let root = try XCTUnwrap(model.posts.first)
        await model.openThread(root)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("sample".utf8).write(to: file)
        defer {
            try? FileManager.default.removeItem(at: file)
            ExplicitReconnectProtocol.onCreate = nil
            ExplicitReconnectProtocol.onUpload = nil
        }
        let original = "Caf\u{e9}"
        for inThread in [false, true] {
            for attachment in [false, true] {
                for replacement in [original, "Cafe\u{301}"] {
                    model.draft = inThread ? "Other draft" : original
                    model.replyDraft = inThread ? original : "Other draft"
                    let started = expectation(description: "Local server received submission")
                    var held: ExplicitReconnectProtocol?
                    let hold: (ExplicitReconnectProtocol) -> Void = { request in
                        held = request
                        started.fulfill()
                    }
                    ExplicitReconnectProtocol.onUpload = hold
                    ExplicitReconnectProtocol.onCreate = { request, _ in hold(request) }
                    let send = Task {
                        if attachment {
                            model.stageAttachments([file], inThread: inThread)
                            model.sendAttachmentBatch()
                        } else if inThread {
                            await model.sendReply()
                        } else {
                            await model.send()
                        }
                    }
                    await fulfillment(of: [started], timeout: 3)
                    XCTAssertEqual(inThread ? model.replyDraft : model.draft, "")
                    if inThread { model.replyDraft = replacement } else { model.draft = replacement }
                    let post: [String: Any] = ["post_id": 200, "channel_id": 93, "thread_id": inThread ? root.id : 0,
                        "creator_id": 10, "type": attachment ? "file" : "normal", "message": original, "create_at": 200]
                    try XCTUnwrap(held).finish(["success": true, "data": post])
                    await send.value
                    if attachment {
                        for _ in 0..<150 where !model.uploads.jobs.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
                        XCTAssertTrue(model.uploads.jobs.isEmpty)
                        XCTAssertNil(model.attachmentBatch)
                    }
                    // A message and a file caption leave the composer when they are sent,
                    // so the same words typed again are a new message.
                    XCTAssertEqual(Array((inThread ? model.replyDraft : model.draft).utf8), Array(replacement.utf8),
                                   "thread=\(inThread), attachment=\(attachment)")
                    XCTAssertEqual(inThread ? model.draft : model.replyDraft, "Other draft")
                }
            }
        }
    }

    func testConfirmedSendReturnsToLatestOnlyWhileItsOriginalContextIsStillInUse() async throws {
        let model = try await model()
        enum Activity: String, CaseIterable { case sameContext, editing, reopenedContext, openedThread, queuedNotification }
        for activity in Activity.allCases {
            XCTAssertTrue(model.navigateToMessage(channelID: 93, postID: 100))
            await model.historyTask?.value
            let root = try XCTUnwrap(model.posts.first)
            model.draft = "Synthetic send"
            let started = expectation(description: "Held synthetic create")
            var held: ExplicitReconnectProtocol?
            ExplicitReconnectProtocol.onCreate = { request, _ in held = request; started.fulfill() }
            defer {
                ExplicitReconnectProtocol.onCreate = nil
                ExplicitReconnectProtocol.latestCreatedPost = nil
            }
            let send = Task { await model.send() }
            await fulfillment(of: [started], timeout: 2)

            let owner = UUID()
            if activity == .editing { model.beginMessageEditing(owner: owner, post: root) }
            if activity == .reopenedContext {
                XCTAssertTrue(model.navigateToMessage(channelID: 93, postID: 100))
                await model.historyTask?.value
            }
            if activity == .openedThread { await model.openThread(root) }
            if activity == .queuedNotification {
                model.liveStatus = .offline
                let scope = try XCTUnwrap(model.notificationRouting.activeScope)
                let click = try XCTUnwrap(ChatNotificationDestination(userInfo:["nativeAccountScope":scope,"nativeChannelID":"93","nativePostID":"100"]))
                model.receiveNotification(click)
            }
            let reader = model.historyViewportToken
            model.draft = "Next unsent draft"
            let post: [String: Any] = [
                "post_id": 200, "channel_id": 93, "creator_id": 10, "type": "normal",
                "message": "Synthetic send", "thread_id": 0, "create_at": 200
            ]
            ExplicitReconnectProtocol.latestCreatedPost = post
            try XCTUnwrap(held).finish(["success": true, "data": post])
            await send.value
            await model.historyTask?.value
            // A thread is beside the conversation, so it does not hold the reader back.
            let moves = activity == .sameContext || activity == .openedThread
            XCTAssertEqual(model.posts.map(\.id), moves ? [100, 200] : [100], activity.rawValue)
            XCTAssertFalse(model.needsDeliveryCheck, activity.rawValue)
            XCTAssertEqual(model.draft, "Next unsent draft", activity.rawValue)
            XCTAssertEqual(model.viewingMessageContext, !moves, activity.rawValue)
            XCTAssertEqual(reader == model.historyViewportToken, !moves, activity.rawValue)
            if activity == .editing {
                XCTAssertEqual(model.activeMessageEditor, owner)
                model.endMessageEditing(owner: owner)
            }
            if activity == .openedThread { XCTAssertEqual(model.threadRoot?.id, root.id) }
            if activity == .queuedNotification {
                model.liveStatus = .live
                XCTAssertTrue(model.openPendingNotification(),"A late send response must preserve the newer click")
                await model.historyTask?.value
                XCTAssertEqual(model.scrollPostID,100)
            }
            XCTAssertNil(model.error, activity.rawValue)
        }
    }
}

private final class ExplicitReconnectProtocol:URLProtocol {
    static var manifestFails = false,bootstrapReads = 0
    static var extraUsers: [[String: Any]] = []
    static var latestCreatedPost: [String: Any]?
    static var onUpload: ((ExplicitReconnectProtocol) -> Void)?
    static var onCreate: ((ExplicitReconnectProtocol, [String: String]) -> Void)?
    override class func canInit(with request:URLRequest)->Bool { true }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        guard request.url?.host == "explicit-reconnect.invalid" else { client?.urlProtocol(self,didFailWithError:URLError(.unsupportedURL));return }
        let path = request.url!.lastPathComponent
        if path == "style.css" {
            let css = ".sticker-dog_01{width:64px;height:64px;background-image:url(images/sticker/1x/dog.png);background-position:0 0;}"
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/css"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(css.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if path == "SYNO.Chat.Sticker" {
            finish(["success": true, "data": ["categories": [["category_id": 1, "name": "Dogs", "stickers": [["sticker_id": 1, "name": "dog_01"]]]]]])
            return
        }
        if path == "config" {
            finish(Self.manifestFails ? [:] : ["libs.skip.js":["SYNO.SDS.Chat.SocketIO":["version":"synthetic"]]])
            return
        }
        if path == "SYNO.API.Info" {
            Self.bootstrapReads += 1
            finish(["success":true,"data":Dictionary(uniqueKeysWithValues:["SYNO.Chat.User","SYNO.Chat.Channel","SYNO.Chat.Misc","SYNO.Chat.Post","SYNO.Chat.Sticker","SYNO.Chat.Admin.Setting"].map { ($0,["path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"] as [String:Any]) })]);return
        }
        if path == "SYNO.Chat.Admin.Setting" {
            finish(["success": true, "data": ["file_size_limit": 1]])
            return
        }
        if path == "SYNO.Chat.Post", request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data") == true,
           let onUpload = Self.onUpload {
            onUpload(self)
            return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty,let stream = request.httpBodyStream {
            stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:2048)
            while stream.hasBytesAvailable { let n = stream.read(&buffer,maxLength:buffer.count);if n <= 0 { break };data.append(contentsOf:buffer.prefix(n)) }
        }
        var query = URLComponents();query.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{$1})
        if path == "SYNO.Chat.User" {
            let owner: [String: Any] = ["user_id":10,"username":"synthetic","nickname":"Synthetic Peter","type":"human","human_type":"dsm"]
            finish(["success":true,"data":["users":[owner] + Self.extraUsers]]);return
        }
        if path == "SYNO.Chat.Channel" { finish(["success":true,"data":["channels":[["channel_id":93,"name":"Synthetic","type":"open","encrypted":false,"unread":0,"is_joined":true]]]]);return }
        if path == "SYNO.Chat.Misc" { finish(["success":true,"data":["acls":[]]]);return }
        if path == "SYNO.Chat.Post", fields["method"] == "create", let onCreate = Self.onCreate {
            onCreate(self, fields)
            return
        }
        if path == "SYNO.Chat.Post",fields["method"] == "list" {
            let root:[String:Any] = ["post_id":100,"channel_id":93,"creator_id":10,"type":"normal","message":"Synthetic root","thread_id":0,"create_at":100,"update_at":0]
            var posts = fields["thread_id"] == "100" ? [] : [root]
            if fields["post_id"] == nil, fields["thread_id"] == nil, let created = Self.latestCreatedPost {
                posts.append(created)
            }
            finish(["success":true,"data":["posts":posts]]);return
        }
        finish(["success":false,"error":["code":102]])
    }
    func finish(_ value:[String:Any]) {
        let data = try! JSONSerialization.data(withJSONObject:value)
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor private final class ExplicitReconnectSocket:ChatSocketTransport {
    let messages:AsyncThrowingStream<URLSessionWebSocketTask.Message,Error>
    private let output:AsyncThrowingStream<URLSessionWebSocketTask.Message,Error>.Continuation
    let id:String
    var cancelled = false
    init(id:String) {
        self.id = id
        var source:AsyncThrowingStream<URLSessionWebSocketTask.Message,Error>.Continuation!
        messages = AsyncThrowingStream { source = $0 };output = source
    }
    func resume() {
        output.yield(.string("0{\"pingInterval\":25000,\"pingTimeout\":60000}"))
        output.yield(.string("40"))
        output.yield(.string("42[\"client.init\",{\"id\":\"\(id)\"}]"))
    }
    func send(_ message:URLSessionWebSocketTask.Message) async throws {}
    func cancel() { cancelled = true;output.finish(throwing:CancellationError()) }
}
