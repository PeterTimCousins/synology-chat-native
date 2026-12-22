import XCTest
import QuickLookUI
import SwiftUI
@testable import SynologyChatNative

@MainActor final class ChatArchiveAttachmentTests:XCTestCase {
    override func setUp() { super.setUp();ArchiveFileProtocol.reset() }
    override func tearDown() { ArchiveFileProtocol.onFile = nil;ArchiveFileProtocol.onStop = nil;super.tearDown() }
    private func model() async throws -> NativeChatPreviewModel {
        func network()->URLSession { let c = URLSessionConfiguration.ephemeral;c.protocolClasses = [ArchiveFileProtocol.self];return URLSession(configuration:c) }
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://archive-file.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:network(),makeAttachmentNetwork:network);try await api.discover()
        let value = NativeChatPreviewModel(client:api,restoreNotificationPreference:false);value.connected = true;value.selection = 93;value.draft = "Keep live draft"
        addTeardownBlock { @MainActor in value.signOutLocally() };return value
    }
    private func source() throws -> ChatArchive { try JSONDecoder().decode(ChatArchive.self,from:JSONSerialization.data(withJSONObject:ArchiveFileProtocol.record)) }
    private func post(_ mutate:((inout [String:Any])->Void)? = nil) throws -> ChatPost { var p = ArchiveFileProtocol.post;mutate?(&p);return try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:p)) }
    private func folder() throws -> URL { let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false);addTeardownBlock { try? FileManager.default.removeItem(at:url) };return url }
    func testArchiveAttachmentPolicyRejectsDeletedEncryptedAndNonFilePosts() throws {
        XCTAssertTrue(try post().supportsArchiveAttachment)
        for value in [try post { $0["delete_at"] = 10 },try post { $0["props"] = ["encrypted":true] },try post { $0["type"] = "normal" },try post { $0.removeValue(forKey:"file_props") }] { XCTAssertFalse(value.supportsArchiveAttachment) }
        let traversal = try post { $0["file_props"] = ["name":"../../test.txt","size":1,"is_image":false] };XCTAssertEqual(traversal.archiveFilename,"test.txt")
    }
    func testArchivePreviewRevalidatesSourceAndKeepsLiveTimelineAndDraft() async throws {
        let model = try await model(),archive = try source(),post = try post()
        let bytes = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:post,maximumBytes:1024,expectedAccount:model.accountGeneration)
        XCTAssertEqual(bytes,ArchiveFileProtocol.payload);XCTAssertEqual(model.selection,93);XCTAssertEqual(model.draft,"Keep live draft");XCTAssertTrue(model.posts.isEmpty)
        XCTAssertEqual(ArchiveFileProtocol.files,1);XCTAssertEqual(ArchiveFileProtocol.archiveReads,2)
        XCTAssertEqual(ArchiveFileProtocol.fileFields["post_id"],"20");XCTAssertEqual(ArchiveFileProtocol.fileFields["method"],"get");XCTAssertEqual(ArchiveFileProtocol.fileFields["version"],"2")
        XCTAssertNil(ArchiveFileProtocol.fileFields["archive_id"])
    }
    func testArchivedPictureUsesTheMediumThumbnailAndIsFetchedOnce() async throws {
        ArchiveFileProtocol.payload = NativeSyntheticClipboardImage.data;ArchiveFileProtocol.fileType = "image/png"
        ArchiveFileProtocol.post["file_props"] = ["name":"synthetic.png","size":900,"is_image":true]
        let model = try await model(),archive = try source(),picture = try post()
        let image = await model.archiveThumbnail(picture,archive:archive); XCTAssertNotNil(image)
        XCTAssertEqual(ArchiveFileProtocol.fileFields["method"],"thumbnail");XCTAssertEqual(ArchiveFileProtocol.fileFields["type"],#""M""#);XCTAssertEqual(ArchiveFileProtocol.fileFields["post_id"],"20")
        _ = await model.archiveThumbnail(picture,archive:archive); XCTAssertEqual(ArchiveFileProtocol.files,1)
        let first = model.archiveThumbnailRequest(picture,archive:archive); model.resyncAfterConnection()
        XCTAssertNotEqual(model.archiveThumbnailRequest(picture,archive:archive),first)
        _ = await model.archiveThumbnail(picture,archive:archive); XCTAssertEqual(ArchiveFileProtocol.files,1,"A reconnect keeps the pictures that loaded")
        XCTAssertNil(model.archiveThumbnailRequest(try post { $0["delete_at"] = 10 },archive:archive))
        XCTAssertNil(model.archiveThumbnailRequest(try post { $0["post_id"] = 31 },archive:archive),"Outside the archive period")
        model.signOutLocally()
        let after = await model.archiveThumbnail(picture,archive:archive); XCTAssertNil(after); XCTAssertEqual(ArchiveFileProtocol.files,1)
    }
    func testArchivedPictureArrivingAfterSignOutOrInBadShapeIsDropped() async throws {
        ArchiveFileProtocol.post["file_props"] = ["name":"synthetic.png","size":900,"is_image":true]
        let model = try await model(),archive = try source(),picture = try post()
        let broken = await model.archiveThumbnail(picture,archive:archive); XCTAssertNil(broken,"A file that is not a picture leaves the file button")
        ArchiveFileProtocol.payload = NativeSyntheticClipboardImage.data;ArchiveFileProtocol.fileType = "image/png"
        ArchiveFileProtocol.onFile = { model.signOutLocally() }
        let late = await model.archiveThumbnail(picture,archive:archive); XCTAssertNil(late)
    }
    func testArchivedReplyRequiresSurvivingParentBeforePreviewAndBeforeCommittingSave() async throws {
        let model = try await model(), archive = try source()
        ArchiveFileProtocol.post["thread_id"] = 10
        let reply = try post()
        for missing in [true, false] {
            ArchiveFileProtocol.root = missing ? nil : ["post_id":10, "channel_id":4, "creator_id":10, "message":"Parent",
                                                       "type":"normal", "create_at":1200, "delete_at":1500]
            do {
                _ = try await model.archivedAttachmentPreview(kind: .private, name: "Synthetic", archive: archive,
                                                               post: reply, maximumBytes: 1024, expectedAccount: model.accountGeneration)
                XCTFail("Opened an archived reply whose parent is unavailable")
            } catch ChatAPIError.invalidResponse {}
        }
        XCTAssertEqual(ArchiveFileProtocol.files, 0)
        let file = try folder().appendingPathComponent("existing.txt")
        let existing = Data("Existing local file".utf8)
        try existing.write(to: file)
        ArchiveFileProtocol.root = ["post_id":10, "channel_id":4, "creator_id":10, "message":"Parent", "type":"normal", "create_at":1200]
        ArchiveFileProtocol.onFile = { ArchiveFileProtocol.root = nil }
        do {
            try await model.saveArchivedAttachment(kind: .private, name: "Synthetic", archive: archive, post: reply,
                                                   to: file, expectedAccount: model.accountGeneration)
            XCTFail("Committed a file after the parent disappeared")
        } catch ChatAPIError.invalidResponse {}
        XCTAssertEqual(ArchiveFileProtocol.files, 1)
        XCTAssertEqual(try Data(contentsOf: file), existing)
    }

    func testArchivedMainAttachmentMustRemainInTheMainConversation() async throws {
        let model = try await model(), archive = try source(), original = try post()
        ArchiveFileProtocol.post["thread_id"] = 10
        do {
            _ = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:original,maximumBytes:1024,expectedAccount:model.accountGeneration)
            XCTFail("A thread reply was opened as the archived main attachment")
        } catch ChatAPIError.invalidResponse {}
        XCTAssertEqual(ArchiveFileProtocol.files,0)
        ArchiveFileProtocol.post["thread_id"] = original.id
        let bytes = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:original,maximumBytes:1024,expectedAccount:model.accountGeneration)
        XCTAssertEqual(bytes,ArchiveFileProtocol.payload)
    }
    func testSavePreservesDestinationWhenArchivedFileMovesToAThreadDuringTransfer() async throws {
        let model = try await model(), archive = try source(), original = try post(), directory = try folder()
        let destination = directory.appendingPathComponent("existing.txt")
        let old = Data("Previous file".utf8)
        try old.write(to:destination)
        ArchiveFileProtocol.onFile = { ArchiveFileProtocol.post["thread_id"] = 10 }
        do {
            try await model.saveArchivedAttachment(kind:.private,name:"Synthetic",archive:archive,post:original,to:destination,expectedAccount:model.accountGeneration)
            XCTFail("A mismatched source replaced the chosen file")
        } catch ChatAPIError.invalidResponse {}
        XCTAssertEqual(model.downloadHistory.first?.failure,ChatAPIError.invalidResponse.errorDescription)
        XCTAssertEqual(ArchiveFileProtocol.files,1)
        XCTAssertEqual(try Data(contentsOf:destination),old)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:directory.path),["existing.txt"])
    }
    func testOversizedArchiveMetadataPreventsDownload() async throws {
        let model = try await model(),archive = try source();ArchiveFileProtocol.post["file_props"] = ["name":"synthetic.txt","size":5000,"is_image":false]
        do { _ = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:try post(),maximumBytes:100,expectedAccount:model.accountGeneration);XCTFail("Oversized preview") } catch { }
        XCTAssertEqual(ArchiveFileProtocol.files,0)
    }
    func testChangedOrMissingCanonicalAttachmentPreventsDownload() async throws {
        let model = try await model(),archive = try source(),old = try post();ArchiveFileProtocol.post["file_props"] = ["name":"changed.txt","size":ArchiveFileProtocol.payload.count,"is_image":false]
        do { _ = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:old,maximumBytes:1024,expectedAccount:model.accountGeneration);XCTFail("Stale file") } catch { }
        ArchiveFileProtocol.missingPost = true
        do { _ = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:old,maximumBytes:1024,expectedAccount:model.accountGeneration);XCTFail("Missing file") } catch { }
        XCTAssertEqual(ArchiveFileProtocol.files,0)
    }
    func testArchivePreviewRejectsReplacedFileWithSameNameAndSize() async throws {
        let model = try await model(), archive = try source()
        var file = try XCTUnwrap(ArchiveFileProtocol.post["file_props"] as? [String:Any])
        file["id"] = 41
        ArchiveFileProtocol.post["file_props"] = file
        let displayed = try post()
        file["id"] = 42
        ArchiveFileProtocol.post["file_props"] = file
        do {
            _ = try await model.archivedAttachmentPreview(kind: .private, name: "Synthetic", archive: archive,
                post: displayed, maximumBytes: 1024, expectedAccount: model.accountGeneration)
            XCTFail("Opened a replacement using the previous file's row")
        } catch ChatAPIError.invalidResponse {}
        XCTAssertEqual(ArchiveFileProtocol.files, 0)
    }
    func testArchiveTransferRetainsFileIDLearnedFromExactPost() async throws {
        let model = try await model(), archive = try source(), displayed = try post()
        var original = try XCTUnwrap(ArchiveFileProtocol.post["file_props"] as? [String:Any])
        original["id"] = 41
        var replacement = original
        replacement["id"] = 42
        ArchiveFileProtocol.post["file_props"] = original
        ArchiveFileProtocol.onFile = { ArchiveFileProtocol.post["file_props"] = replacement }
        do {
            _ = try await model.archivedAttachmentPreview(kind: .private, name: "Synthetic", archive: archive,
                post: displayed, maximumBytes: 1024, expectedAccount: model.accountGeneration)
            XCTFail("Returned bytes after the exact post changed file ID")
        } catch ChatAPIError.invalidResponse {}

        let destination = try folder().appendingPathComponent("existing.txt")
        let previous = Data("Previous file".utf8)
        try previous.write(to: destination)
        ArchiveFileProtocol.post["file_props"] = original
        do {
            try await model.saveArchivedAttachment(kind: .private, name: "Synthetic", archive: archive,
                post: displayed, to: destination, expectedAccount: model.accountGeneration)
            XCTFail("Replaced the local file after the remote attachment changed")
        } catch ChatAPIError.invalidResponse {}
        XCTAssertEqual(try Data(contentsOf: destination), previous)
        XCTAssertEqual(ArchiveFileProtocol.files, 2)

        ArchiveFileProtocol.onFile = { ArchiveFileProtocol.post["message"] = "Updated caption" }
        let bytes = try await model.archivedAttachmentPreview(kind: .private, name: "Synthetic", archive: archive,
            post: displayed, maximumBytes: 1024, expectedAccount: model.accountGeneration)
        XCTAssertEqual(bytes, ArchiveFileProtocol.payload)
    }
    func testClosingArchivedOfficeSheetReleasesThePreviewWhileItsViewIsRetained() async throws {
        let model = try await model(), archive = try source()
        let previousPayload = ArchiveFileProtocol.payload
        defer { ArchiveFileProtocol.payload = previousPayload }
        ArchiveFileProtocol.payload = Data(#"{\rtf1 Test archive document}"#.utf8)
        ArchiveFileProtocol.post["file_props"] = ["name":"note.rtf", "size":ArchiveFileProtocol.payload.count]
        let target = try post()
        let viewer = NativeArchiveAttachmentView(model: model, kind: .private, name: "Synthetic", archive: archive,
            post: target, context: [target], rootID: nil, hasOlder: false, hasNewer: false,
            loadPage: { _, _ in nil }, showMessage: { _ in })
        let parent = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 750),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.alphaValue = 0
        parent.contentView = NSHostingView(rootView: Color.clear.sheet(isPresented: .constant(true)) { viewer })
        parent.orderBack(nil)
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.contentView = nil
            parent.close()
        }
        func quickLook(in view: NSView) -> QLPreviewView? {
            if let preview = view as? QLPreviewView { return preview }
            return view.subviews.lazy.compactMap(quickLook).first
        }
        var preview: QLPreviewView?
        for _ in 0..<100 {
            if let host = parent.attachedSheet?.contentView {
                host.layoutSubtreeIfNeeded()
                preview = quickLook(in: host)
                if preview?.previewItem != nil { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let retained = try XCTUnwrap(preview), file = try XCTUnwrap(retained.previewItem?.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: file), ArchiveFileProtocol.payload)
        let sheet = try XCTUnwrap(parent.attachedSheet)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(sheet.performKeyEquivalent(with: escape))
        for _ in 0..<50 where FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
        XCTAssertNil(retained.previewItem)
        XCTAssertEqual(model.draft, "Keep live draft")
    }
    func testStaleAccountAndUnavailableArchivePreventFileRequest() async throws {
        let model = try await model(),archive = try source(),post = try post()
        do { _ = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:post,maximumBytes:1024,expectedAccount:model.accountGeneration - 1);XCTFail("Old account") } catch { }
        XCTAssertEqual(ArchiveFileProtocol.archiveReads,0)
        ArchiveFileProtocol.available = false
        do { _ = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:post,maximumBytes:1024,expectedAccount:model.accountGeneration);XCTFail("Missing archive") } catch { }
        XCTAssertEqual(ArchiveFileProtocol.files,0)
    }
    func testSaveCommitsOriginalAfterFreshReadbackAndPreservesLiveState() async throws {
        let model = try await model(),archive = try source(),post = try post(),root = try folder(),destination = root.appendingPathComponent("saved.txt")
        try Data("old".utf8).write(to:destination)
        try await model.saveArchivedAttachment(kind:.private,name:"Synthetic",archive:archive,post:post,to:destination,expectedAccount:model.accountGeneration)
        XCTAssertEqual(try Data(contentsOf:destination),ArchiveFileProtocol.payload);XCTAssertEqual(ArchiveFileProtocol.archiveReads,2)
        let receipt = try XCTUnwrap(model.downloadHistory.first);XCTAssertEqual(receipt.state,.saved);XCTAssertEqual(receipt.filename,"saved.txt");XCTAssertEqual(receipt.fileBytes,Int64(ArchiveFileProtocol.payload.count));XCTAssertEqual(model.downloadPreferences.lastFolder?.path,root.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path),["saved.txt"]);XCTAssertEqual(model.selection,93);XCTAssertEqual(model.draft,"Keep live draft")
    }
    func testArchiveAndLiveSavesShareTheHistoryOfTheChosenDestination() async throws {
        let model = try await model(), archive = try source(), archived = try post()
        let folder = try folder(), destination = folder.appendingPathComponent("shared.txt")
        let channel = try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":93,"type":"private","name":"Live","encrypted":false,"unread":0}"#.utf8))
        let live = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"channel_id":93,"post_id":100,"creator_id":10,"type":"file","message":"","create_at":1000,"file_props":{"name":"live.txt"}}"#.utf8))
        model.channels = [channel]
        await model.saveAttachment(live, chooseDestination: { _ in destination })
        let first = try XCTUnwrap(model.downloadHistory.first)
        XCTAssertEqual(first.state, .saved)
        try await model.saveArchivedAttachment(kind: .private, name: "Synthetic", archive: archive,
                                              post: archived, to: destination, expectedAccount: model.accountGeneration)
        let second = try XCTUnwrap(model.downloadHistory.first)
        XCTAssertEqual(first.state, .replaced)
        XCTAssertEqual(second.state, .saved)
        await model.saveAttachment(live, chooseDestination: { _ in destination })
        await model.refreshDownloadFiles()
        XCTAssertEqual(second.state, .replaced)
        XCTAssertFalse(model.canUseSavedDownload(second))
        XCTAssertTrue(model.canRetryDownload(second))
        XCTAssertEqual(model.downloadHistory.first?.state, .saved)
    }

    func testArchiveDisappearingDuringDownloadPreservesDestinationAndCleansStaging() async throws {
        let model = try await model(),archive = try source(),post = try post(),root = try folder(),destination = root.appendingPathComponent("saved.txt"),old = Data("Keep existing".utf8)
        try old.write(to:destination);ArchiveFileProtocol.onFile = { ArchiveFileProtocol.available = false }
        do { try await model.saveArchivedAttachment(kind:.private,name:"Synthetic",archive:archive,post:post,to:destination,expectedAccount:model.accountGeneration);XCTFail("Missing archive committed") } catch { }
        XCTAssertEqual(try Data(contentsOf:destination),old);XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path),["saved.txt"])
    }
    func testSignOutDuringFileRetrievalCannotCommitDestination() async throws {
        let model = try await model(),archive = try source(),post = try post(),root = try folder(),destination = root.appendingPathComponent("saved.txt"),old = Data("Keep existing".utf8),expected = model.accountGeneration
        try old.write(to:destination);ArchiveFileProtocol.onFile = { model.signOutLocally() }
        do { try await model.saveArchivedAttachment(kind:.private,name:"Synthetic",archive:archive,post:post,to:destination,expectedAccount:expected);XCTFail("Signed-out save committed") } catch { }
        XCTAssertEqual(try Data(contentsOf:destination),old);XCTAssertEqual(ArchiveFileProtocol.archiveReads,1);XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path),["saved.txt"])
    }
    func testPreviewRejectsDisappearedSourceAfterBytesArrive() async throws {
        let model = try await model(),archive = try source(),post = try post();ArchiveFileProtocol.onFile = { ArchiveFileProtocol.available = false }
        do { _ = try await model.archivedAttachmentPreview(kind:.private,name:"Synthetic",archive:archive,post:post,maximumBytes:1024,expectedAccount:model.accountGeneration);XCTFail("Invalidated preview published") } catch { }
        XCTAssertEqual(ArchiveFileProtocol.files,1)
    }
    func testCancelledSaveStopsDownloadAndPreservesExistingFile() async throws {
        let model = try await model(),archive = try source(),post = try post(),root = try folder(),destination = root.appendingPathComponent("saved.txt"),old = Data("Keep existing".utf8)
        try old.write(to:destination);let started = expectation(description:"Download started"),stopped = expectation(description:"Download stopped")
        ArchiveFileProtocol.stall = true;ArchiveFileProtocol.onFile = { started.fulfill() };ArchiveFileProtocol.onStop = { stopped.fulfill() }
        let task = Task { try await model.saveArchivedAttachment(kind:.private,name:"Synthetic",archive:archive,post:post,to:destination,expectedAccount:model.accountGeneration) }
        await fulfillment(of:[started],timeout:3);task.cancel()
        do { try await task.value;XCTFail("Cancelled save succeeded") } catch { }
        await fulfillment(of:[stopped],timeout:3)
        XCTAssertEqual(try Data(contentsOf:destination),old);XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:root.path),["saved.txt"])
    }
}
private final class ArchiveFileProtocol:URLProtocol {
    static let record:[String:Any] = ["archive_id":6,"post_start":1000,"post_end":2000,"post_id_start":0,"post_id_end":30,"props":["reason":"channel_closed","trigger_user_id":10,"channel":["channel_id":4,"name":"Synthetic","type":"private","encrypted":false,"unread":0]]]
    static var payload = Data("Synthetic archived attachment\n".utf8)
    static var fileType = "application/octet-stream"
    static var root: [String:Any]?
    static var post:[String:Any] = [:]
    static var available = true,missingPost = false,stall = false
    static var files = 0,archiveReads = 0
    static var fileFields:[String:String] = [:]
    static var onFile:(()->Void)?,onStop:(()->Void)?
    private var isFile = false
    static func reset() { payload = Data("Synthetic archived attachment\n".utf8);fileType = "application/octet-stream";root = nil;available = true;missingPost = false;stall = false;files = 0;archiveReads = 0;fileFields = [:];onFile = nil;onStop = nil;post = ["post_id":20,"channel_id":4,"creator_id":10,"message":"Synthetic","type":"file","create_at":1500,"file_props":["name":"synthetic.txt","size":payload.count,"is_image":false]] }
    override class func canInit(with request:URLRequest)->Bool { true }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        if request.url!.path.contains("SYNO.API.Info") { finish(["success":true,"data":Dictionary(uniqueKeysWithValues:["SYNO.Chat.Archive","SYNO.Chat.Post","SYNO.Chat.Post.File"].map { ($0,["path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"] as [String:Any]) })]);return }
        var data = request.httpBody ?? Data()
        if data.isEmpty,let stream = request.httpBodyStream { stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:2048);while stream.hasBytesAvailable { let n = stream.read(&buffer,maxLength:buffer.count);if n <= 0 { break };data.append(contentsOf:buffer.prefix(n)) } }
        var parts = URLComponents();parts.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        let fields = Dictionary((parts.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last }),api = request.url!.lastPathComponent
        if api == "SYNO.Chat.Post.File" {
            isFile = true;Self.files += 1;Self.fileFields = fields
            DispatchQueue.main.async { Self.onFile?();if !Self.stall { self.respond(Self.payload,headers:["Content-Type":Self.fileType,"Content-Disposition":"attachment; filename=synthetic.txt"]) } };return
        }
        if api == "SYNO.Chat.Archive" { Self.archiveReads += 1;finish(["success":true,"data":["archives":Self.available ? [Self.record] : []]]);return }
        if fields["post_id"] == "10" {
            finish(["success": true, "data": ["posts": Self.root.map { [$0] } ?? []]])
            return
        }
        finish(["success":true,"data":["posts":Self.missingPost ? [] : [Self.post]]])
    }
    func finish(_ object:[String:Any]) { respond(try! JSONSerialization.data(withJSONObject:object),headers:["Content-Type":"application/json"]) }
    func respond(_ data:Data,headers:[String:String]) { client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:headers)!,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self) }
    override func stopLoading() { if isFile { DispatchQueue.main.async { Self.onStop?() } } }
}
