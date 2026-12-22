import XCTest
import SwiftUI
import AppKit
@testable import SynologyChatNative

@MainActor final class LibraryFileOptionsTests: XCTestCase {
    override func tearDown() { LibraryFileStub.handler = nil; LibraryFileStub.hold = false; LibraryFileStub.held = nil; super.tearDown() }
    private func api() async throws -> ChatAPIClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [LibraryFileStub.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://library.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:config))
        try await api.discover();return api
    }
    private func post(_ id: Int, name: String? = nil, image: Bool = false, type: String = "file") throws -> ChatPost {
        var props:[String:Any] = ["is_image":image]
        if let name { props["name"] = name }
        return try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:["post_id":id,"channel_id":93,"creator_id":10,"message":"Synthetic library test","type":type,"create_at":id,"file_props":props]))
    }
    private func model(_ api:ChatAPIClient) throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false)
        model.connected = true;model.liveStatus = .live;model.selection = 93
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Synthetic","type":"private","encrypted":false,"unread":0}"#.utf8))]
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    func testResizingFilesPanelKeepsReadingPositionAndBothPanesInBounds() async throws {
        LibraryFileStub.handler = { _ in Data(#"{"success":true,"data":{"search_results":[],"total":0}}"#.utf8) }
        let model = try await model(api())
        model.posts = try (500..<550).map { try post($0, type: "normal") }
        model.draft = "Unsent draft"
        let root = NativeChatPreviewView(model: model, appearancePreferences: NativeAppearancePreferences(defaults: nil))
            .usingNativeMessageViewport()
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 660),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func element(_ label: String) -> AnyObject? {
            var pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityLabel?() == label { return item }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }
        func waitForLayout(_ ready: () -> Bool) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("The conversation and Files panel did not reach the expected layout at width \(host.bounds.width)")
        }

        try await waitForLayout { element("Files and links") != nil }
        let open = try XCTUnwrap(element("Files and links"))
        XCTAssertEqual(open.accessibilityPerformPress?(), true)
        func reader(in view: NSView) -> NativeTimelineScrollView? {
            if let scroll = view as? NativeTimelineScrollView { return scroll }
            for child in view.subviews {
                if let scroll = reader(in: child) { return scroll }
            }
            return nil
        }
        let scroll = try XCTUnwrap(reader(in: host))
        let document = try XCTUnwrap(scroll.documentView as? NativeVirtualTimeline.Document)
        let target = NativeTableTimelineState.Row.post(520)
        try await waitForLayout { document.canonicalRows.contains(target) }
        let index = try XCTUnwrap(document.canonicalRows.firstIndex(of: target))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.rect(ofRow: index).minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(nanoseconds: 100_000_000)
        let startingOffset = document.rect(ofRow: index).minY - scroll.documentVisibleRect.minY
        XCTAssertLessThan(abs(startingOffset), scroll.documentVisibleRect.height)
        func assertReadingPosition(_ context: String) throws {
            let active = try XCTUnwrap(reader(in: host))
            let liveDocument = try XCTUnwrap(active.documentView as? NativeVirtualTimeline.Document)
            let row = try XCTUnwrap(liveDocument.canonicalRows.firstIndex(of: target), context)
            XCTAssertEqual(liveDocument.rect(ofRow: row).minY - active.documentVisibleRect.minY,
                           startingOffset, accuracy: 2, context)
        }
        for width in [1120, 840, 800, 1120, 840] {
            window.setContentSize(NSSize(width: width, height: 660))
            try await waitForLayout {
                guard let reader = element("Conversation messages")?.accessibilityFrame?(),
                      let close = element("Close files and links")?.accessibilityFrame?() else { return false }
                let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
                let sidebarWidth = reader.minX - bounds.minX
                let sidebarFits = width < 1100 ? (0...NativeChatMetrics.pageMargin + 2).contains(sidebarWidth) : sidebarWidth >= 230
                return sidebarFits && reader.width >= 480 && reader.height >= 250 && close.width > 0
                    && reader.maxX <= close.minX && close.maxX <= bounds.maxX
            }
            try assertReadingPosition("Reading position at width \(width)")
        }
        let close = try XCTUnwrap(element("Close files and links"))
        XCTAssertEqual(close.accessibilityPerformPress?(), true)
        try await waitForLayout {
            guard let frame = element("Conversation messages")?.accessibilityFrame?() else { return false }
            return element("Close files and links") == nil && frame.minX - window.frame.minX >= 230
        }
        try assertReadingPosition("Reading position after closing Files at compact width")
        XCTAssertEqual(model.selection, 93)
        XCTAssertEqual(model.draft, "Unsent draft")
    }

    func testAllOptionCombinationsUseScopedV5FileSearchAndClearImageFilter() async throws {
        var calls:[[String:String]] = []
        LibraryFileStub.handler = { fields in calls.append(fields);return Data(#"{"success":true,"data":{"search_results":[],"total":0}}"#.utf8) }
        let api = try await api()
        for category in ChatLibraryFileOptions.Category.allCases {
            for sort in ChatLibraryFileOptions.Sort.allCases {
                _ = try await api.conversationFiles(channelID:93,query:"synthetic",offset:25,options:.init(sort:sort,category:category))
                let call = try XCTUnwrap(calls.last)
                XCTAssertEqual(call["method"],"search");XCTAssertEqual(call["version"],"5")
                XCTAssertEqual(call["in"],"[93]");XCTAssertEqual(call["post_type"],#"["file"]"#)
                XCTAssertEqual(call["file_type"],category == .images ? #"["image"]"# : "[]")
                XCTAssertEqual(call["sort_by"],"\"\(sort.rawValue)\"");XCTAssertEqual(call["offset"],"25");XCTAssertEqual(call["limit"],"25")
                XCTAssertNil(call["has"])
            }
        }
        XCTAssertEqual(calls.count,4)
        for (channel,offset) in [(Int64(0),0),(Int64(93),-1)] {
            do { _ = try await api.conversationFiles(channelID:channel,query:"",offset:offset,options:.init());XCTFail() } catch { }
        }
        XCTAssertEqual(calls.count,4)
    }
    func testNameAndNewestOrderAndEqualNameTie() throws {
        let values = [try post(1,name:"z.txt"),try post(2,name:"a.txt"),try post(3,name:"a.txt")]
        XCTAssertEqual(ChatLibraryFileOptions(sort:.newest).ordered(values).map(\.id),[3,2,1])
        XCTAssertEqual(ChatLibraryFileOptions(sort:.name).ordered(values).map(\.id),[2,3,1])
        let reverse = [try post(4,name:"a.txt"),try post(5,name:"z.txt"),try post(6,name:"b.txt")]
        XCTAssertEqual(ChatLibraryFileOptions(sort:.name).ordered(reverse).map(\.id),[4,6,5])
        XCTAssertEqual(ChatLibraryFileOptions(sort:.newest).ordered(reverse).map(\.id),[6,5,4])
    }
    func testMissingNamesPreserveServerOrderInsteadOfInventingLabels() throws {
        let values = [try post(2,name:"z.txt"),try post(1)]
        XCTAssertEqual(ChatLibraryFileOptions(sort:.name).ordered(values).map(\.id),[2,1])
    }
    func testEncryptedFilesAreOrderedByReadableNameWithUnreadableNamesLast() throws {
        // The sealed names would give the opposite order.
        let names: [Int64: String] = [1: "Zebra.txt", 2: "apple.txt", 4: "Mango.txt"]
        let values = [try post(5,name:"c"),try post(4,name:"d"),try post(3,name:"a"),try post(2,name:"z"),try post(1,name:"b")]
        let options = ChatLibraryFileOptions(sort:.name)
        XCTAssertEqual(options.ordered(values,readableName:{ names[$0.id] }).map(\.id),[2,4,1,5,3])
        XCTAssertEqual(options.ordered(values.reversed(),readableName:{ names[$0.id] }).map(\.id),[2,4,1,3,5])
        XCTAssertEqual(ChatLibraryFileOptions(sort:.newest).ordered(values,readableName:{ names[$0.id] }).map(\.id),[5,4,3,2,1])
        XCTAssertEqual(options.ordered(values).map(\.id),[3,1,5,4,2],"An ordinary conversation keeps the server's names")
    }
    func testReorderingKeepsLoadedPagesAndLaterPagesJoinTheOrder() async throws {
        let store = NativeConversationLibraryStore(),names: [Int64: String] = [30: "Beta", 20: "Alpha", 10: "Aardvark"]
        let pages = [0: [try post(30,name:"1"),try post(20,name:"2")],2: [try post(10,name:"3")]]
        var offsets: [Int] = []
        func load(_ action: NativeConversationLibraryStore.LoadAction,_ options: ChatLibraryFileOptions) {
            store.load(kind:.files,query:"",channelID:93,action:action,fileOptions:options,readableName:{ names[$0.id] }) { _,offset,_ in
                offsets.append(offset);return .init(search_results:pages[offset] ?? [],total:3)
            }
        }
        load(.replace,.init()); await store.task?.value
        XCTAssertEqual(store.posts.map(\.id),[30,20]); XCTAssertTrue(store.nextPageFollowsTheList)
        store.reorder(.init(sort:.name)); XCTAssertEqual(store.posts.map(\.id),[20,30]); XCTAssertEqual(offsets,[0],"Sorting asks for nothing")
        XCTAssertTrue(store.hasMore); XCTAssertFalse(store.nextPageFollowsTheList,"Scrolling must not add files above the ones being read")
        load(.more,.init(sort:.name)); await store.task?.value
        XCTAssertEqual(store.posts.map(\.id),[10,20,30]); XCTAssertEqual(offsets,[0,2])
        store.reorder(.init()); XCTAssertEqual(store.posts.map(\.id),[30,20,10]); XCTAssertFalse(store.nextPageFollowsTheList)
        store.clear(); store.reorder(.init(sort:.name)); XCTAssertTrue(store.posts.isEmpty)
    }
    func testEncryptedFilesUseTheirDecryptedNamesAndAnUnchangedRequest() async throws {
        struct Fixture:Decodable { let password,publicKey,wrappedPrivateKey,wrappedChannelKey,channelKey:String }
        let f = try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:XCTUnwrap(Bundle.module.url(forResource:"ChatCrypto",withExtension:"json",subdirectory:"Fixtures"))))
        let key = try ChatContentCrypto.decodeBase64(f.channelKey),keys = ChatEncryptionSession()
        try keys.unlock(.init(public_key:f.publicKey,private_key_enc:f.wrappedPrivateKey),password:f.password)
        var calls:[[String:String]] = []
        LibraryFileStub.handler = { fields in calls.append(fields);return Data(#"{"success":true,"data":{"search_results":[],"total":0}}"#.utf8) }
        let model = NativeChatPreviewModel(client:try await api(),restoreNotificationPreference:false,encryption:keys)
        model.connected = true;model.liveStatus = .live;model.selection = 93;defer { model.signOutLocally() }
        let object:[String:Any] = ["channel_id":93,"name":"Sealed","type":"private","encrypted":true,"unread":0,"is_joined":true,"channel_key_enc":f.wrappedChannelKey]
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:JSONSerialization.data(withJSONObject:object))]
        let sealed = try post(1,name:ChatContentCrypto.encryptFilename("Readable plan.pdf",key:key))
        XCTAssertEqual(model.readableAttachmentName(sealed),"Readable plan.pdf"); XCTAssertNil(model.readableAttachmentName(try post(2,name:"not sealed")))
        _ = try await model.conversationFiles(channelID:93,query:"",offset:0,options:.init(sort:.name))
        XCTAssertEqual(calls.last?["sort_by"],"\"create_at\"","The server never sorts names it cannot read")
        _ = try await renderEvidence(NativeConversationLibrary(model:model,channelID:93,close:{ }),name:"encrypted-files-sort",width:340,height:420)
        model.lockEncryption(reload:false); XCTAssertNil(model.readableAttachmentName(sealed))
    }
    func testImageCategoryRejectsUnprovenImagesAndNonFileRows() throws {
        let images = ChatLibraryFileOptions(category:.images)
        XCTAssertTrue(images.includes(try post(1,name:"a.png",image:true)))
        XCTAssertFalse(images.includes(try post(2,name:"pretend.png")))
        XCTAssertFalse(images.includes(try post(3,name:"a.png",image:true,type:"normal")))
    }
    func testFilteredPagingAdvancesByRawServerRows() async throws {
        let store = NativeConversationLibraryStore();let options = ChatLibraryFileOptions(category:.images)
        let first = try (1...25).map { try post($0,name:"synthetic-\($0)",image:$0 == 1 || $0 == 25) }
        store.load(kind:.files,query:"",channelID:93,fileOptions:options) { _,offset,_ in
            XCTAssertEqual(offset,0);return .init(search_results:first,total:26)
        }
        await store.task?.value;XCTAssertEqual(store.posts.map(\.id),[25,1]);XCTAssertTrue(store.hasMore)
        store.load(kind:.files,query:"",channelID:93,action:.more,fileOptions:options) { _,offset,_ in
            XCTAssertEqual(offset,25);return .init(search_results:[try self.post(26,name:"latest.png",image:true)],total:26)
        }
        await store.task?.value;XCTAssertEqual(store.posts.map(\.id),[26,25,1]);XCTAssertFalse(store.hasMore)
    }
    func testOptionChangeCannotPublishOldUncooperativeResult() async throws {
        let store = NativeConversationLibraryStore();var resume:CheckedContinuation<ChatSearchPage,Never>?
        store.load(kind:.files,query:"",channelID:93,fileOptions:.init()) { _,_,_ in await withCheckedContinuation { resume = $0 } }
        while resume == nil { await Task.yield() };let old = store.task
        let image = try post(2,name:"current.png",image:true)
        store.load(kind:.files,query:"",channelID:93,fileOptions:.init(sort:.name,category:.images)) { _,_,_ in .init(search_results:[image],total:1) }
        await store.task?.value;resume?.resume(returning:.init(search_results:[try post(1,name:"old.txt")],total:1));await old?.value
        XCTAssertEqual(store.posts.map(\.id),[2]);XCTAssertNil(store.failure)
    }
    func testModelRejectsClosedEncryptedUnknownAndDisconnectedChannels() async throws {
        var requests = 0;LibraryFileStub.handler = { _ in requests += 1;return Data(#"{"success":true,"data":{"search_results":[]}}"#.utf8) }
        let model = try model(await api())
        for channel in [Int64(99),93] {
            if channel == 93 { model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Closed","type":"private","encrypted":false,"unread":0,"is_closed":true}"#.utf8))] }
            do { _ = try await model.conversationFiles(channelID:channel,query:"",offset:0,options:.init());XCTFail() } catch { }
        }
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Locked","type":"private","encrypted":true,"unread":0}"#.utf8))]
        do { _ = try await model.conversationFiles(channelID:93,query:"",offset:0,options:.init());XCTFail() } catch { }
        model.signOutLocally()
        do { _ = try await model.conversationFiles(channelID:93,query:"",offset:0,options:.init());XCTFail() } catch { }
        XCTAssertEqual(requests,0)
    }
    func testModelDropsFilePageAfterSignOut() async throws {
        let started = expectation(description:"File page held")
        LibraryFileStub.hold = true;LibraryFileStub.handler = { _ in started.fulfill();return Data() }
        let model = try model(await api())
        let operation = Task { try await model.conversationFiles(channelID:93,query:"",offset:0,options:.init()) }
        await fulfillment(of:[started],timeout:2);model.signOutLocally()
        LibraryFileStub.held?.finish(Data(#"{"success":true,"data":{"search_results":[],"total":0}}"#.utf8))
        do { _ = try await operation.value;XCTFail() } catch { }
        XCTAssertTrue(model.posts.isEmpty)
    }
}

private final class LibraryFileStub: URLProtocol {
    static var handler:(([String:String]) throws -> Data)?
    static var hold = false
    static var held:LibraryFileStub?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.path.contains("SYNO.API.Info") { finish(Data(#"{"success":true,"data":{"SYNO.Chat.Post":{"path":"entry.cgi","minVersion":1,"maxVersion":8,"requestFormat":"JSON"}}}"#.utf8));return }
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty,let stream = request.httpBodyStream {
            stream.open();defer {stream.close()};var buffer = [UInt8](repeating:0,count:2048)
            while stream.hasBytesAvailable { let count = stream.read(&buffer,maxLength:buffer.count);if count <= 0 {break};bytes.append(contentsOf:buffer.prefix(count)) }
        }
        var query = URLComponents();query.percentEncodedQuery = String(decoding:bytes,as:UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{_,last in last})
        do { let value = try Self.handler?(fields) ?? Data();if Self.hold {Self.held = self} else {finish(value)} }
        catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    func finish(_ data:Data) {
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
