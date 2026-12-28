import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor extension NSWindow {
    func clickGallery(at point: NSPoint, count: Int = 1) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
                eventNumber: 1, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0))
            sendEvent(click)
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

@MainActor final class ChatImageHistoryTests: XCTestCase {
    private func row(_ id:Int,channel:Int = 93,thread:Int = 0,image:Bool = true,deleted:Bool = false) -> [String:Any] {
        ["post_id":id,"channel_id":channel,"creator_id":10,"message":"Synthetic gallery image","type":"file","create_at":id,"thread_id":thread,"delete_at":deleted ? 1 : 0,"file_props":["name":"synthetic.png","is_image":image,"size":10]]
    }
    private func post(_ id:Int,thread:Int = 0) throws -> ChatPost { try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row(id,thread:thread))) }
    private func page(_ rows:[[String:Any]]) -> Data { try! JSONSerialization.data(withJSONObject:["success":true,"data":["posts":rows]]) }
    private func api() async throws -> ChatAPIClient {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [GalleryProtocol.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://synthetic.test")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:config),makeAttachmentNetwork:{ URLSession(configuration:config) })
        try await api.discover();return api
    }
    private func model() async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(client:try await api(),restoreNotificationPreference:false)
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Synthetic","type":"anonymous","encrypted":false,"unread":0}"#.utf8))]
        model.selection = 93;model.connected = true;model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    override func setUp() {
        super.setUp();GalleryProtocol.history = nil
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:2,pixelsHigh:2,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        GalleryProtocol.png = bitmap.representation(using:.png,properties:[:])!
    }
    override func tearDown() { GalleryProtocol.history = nil;super.tearDown() }

    private func deliverImageEvent(_ name: String, id: Int64, thread: Int64 = 0, to model: NativeChatPreviewModel) async {
        model.handleLiveEvent(.init(name: name, payload: .object([
            "channel_id": .integer(93), "post_id": .integer(id), "thread_id": .integer(thread)
        ])))
        for task in Array(model.eventTasks.values) { await task.value }
    }

    func testSeparatePDFStartsAtDisplayedPageAndRetainsPageAndZoomAfterSourceSheetCloses() async throws {
        let model = try await model()
        let sample = PDFDocument()
        let image = NSImage(size: NSSize(width: 200, height: 320), flipped: false) { bounds in
            NSColor.white.setFill()
            bounds.fill()
            return true
        }
        for index in 0..<3 { sample.insert(try XCTUnwrap(PDFPage(image: image)), at: index) }
        let bytes = try XCTUnwrap(sample.dataRepresentation())
        var file = row(101, image: false)
        file["file_props"] = ["name": "Reading.pdf", "size": bytes.count, "is_image": false]
        let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: file))
        GalleryProtocol.history = { request, _ in request.respond(self.page([file])) }
        var transfers = 0
        GalleryProtocol.attachment = { request, _ in
            transfers += 1
            request.respond(bytes, mime: "application/pdf")
        }
        defer { GalleryProtocol.attachment = nil }
        model.openDocumentPreview(post)
        await model.documentPreviewTask?.value
        guard case .pdf(let sheetDocument) = model.documentPreviewContent else { return XCTFail("Missing PDF sheet") }
        let viewer = try XCTUnwrap(model.originalWindow(for: .current(post), style: .dark, initialPage: 2))
        await viewer.task?.value
        guard case .pdf(let document) = viewer.display else { return XCTFail("Missing independent PDF") }
        XCTAssertFalse(sheetDocument === document)
        let host = try XCTUnwrap(viewer.window?.contentView)
        func pdfView(in view: NSView) -> PDFView? {
            if let pdf = view as? PDFView { return pdf }
            return view.subviews.lazy.compactMap(pdfView).first
        }
        for _ in 0..<100 where pdfView(in: host)?.currentPage !== document.page(at: 1) {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let reader = try XCTUnwrap(pdfView(in: host))
        XCTAssertTrue(reader.currentPage === document.page(at: 1))
        reader.goToNextPage(nil)
        reader.autoScales = false
        reader.scaleFactor = 1.5
        model.closeDocumentPreview()
        model.collectionResyncs.send(model.accountGeneration)
        await viewer.task?.value
        XCTAssertTrue(model.originalWindow(for: .current(post), style: .dark) === viewer)
        XCTAssertTrue(reader.currentPage === document.page(at: 2))
        XCTAssertEqual(reader.scaleFactor, 1.5, accuracy: 0.001)
        XCTAssertEqual(transfers, 2)
        model.signOutLocally()
        XCTAssertNil(viewer.display)
        XCTAssertNil(viewer.window?.contentView)
    }

    func testDetachedOriginalKeepsItsFileWhenGalleryClosesAndClearsItWhenReplyParentIsDeleted() async throws {
        let model = try await model()
        let original = try post(102, thread: 100)
        let item = row(102, thread: 100)
        GalleryProtocol.history = { request, fields in
            if fields["post_id"] == "100" {
                XCTAssertNil(fields["thread_id"])
                request.respond(self.page([self.row(100)]))
            } else {
                XCTAssertEqual(fields["thread_id"], "100")
                request.respond(self.page([item]))
            }
        }
        var reads: [String] = []
        GalleryProtocol.attachment = { request, fields in
            reads.append(fields["method"] ?? "")
            request.respond(GalleryProtocol.png, mime: "image/png")
        }
        defer { GalleryProtocol.attachment = nil }
        let viewer = try XCTUnwrap(model.originalWindow(for: .current(original), style: .dark))
        await viewer.task?.value
        XCTAssertEqual(reads, ["get"])
        XCTAssertNotNil(viewer.image?.image)
        XCTAssertNil(viewer.failure)
        XCTAssertTrue(model.originalWindow(for: .current(original), style: .dark) === viewer)
        model.closeImageViewer()
        model.selectConversation(nil)
        XCTAssertNotNil(viewer.display)
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object([
            "channel_id": .integer(93), "post_id": .integer(100)
        ])))
        XCTAssertNil(viewer.window?.contentView)
        XCTAssertNil(viewer.display)
        XCTAssertNil(model.originalWindow(for: .current(original), style: .dark))
    }

    func testDetachedReplyReconnectChecksItsParentAndFileWithoutDownloadingTheImageAgain() async throws {
        let model = try await model()
        let post = try post(102, thread: 100)
        let root = row(100)
        var reply = row(102, thread: 100)
        var checked: [Int] = []
        var rootPresent = true
        var offline = false
        GalleryProtocol.history = { request, fields in
            let id = Int(fields["post_id"] ?? "") ?? 0
            checked.append(id)
            if offline {
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
            } else {
                request.respond(self.page(id == 100 ? (rootPresent ? [root] : []) : [reply]))
            }
        }
        var downloads = 0
        GalleryProtocol.attachment = { request, _ in
            downloads += 1
            request.respond(GalleryProtocol.png, mime: "image/png")
        }
        defer { GalleryProtocol.attachment = nil }
        let viewer = try XCTUnwrap(model.originalWindow(for: .current(post), style: .dark))
        await viewer.task?.value
        let original = try XCTUnwrap(viewer.image?.image)
        checked.removeAll()
        reply["message"] = "Edited caption"
        model.collectionResyncs.send(model.accountGeneration)
        await viewer.task?.value
        XCTAssertEqual(checked, [100, 102])
        XCTAssertTrue(viewer.image?.image === original)
        offline = true
        model.collectionResyncs.send(model.accountGeneration)
        await viewer.task?.value
        XCTAssertNotNil(viewer.failure)
        XCTAssertTrue(viewer.image?.image === original)
        offline = false
        viewer.reload()
        await viewer.task?.value
        XCTAssertNil(viewer.failure)
        XCTAssertTrue(viewer.image?.image === original)
        rootPresent = false
        checked.removeAll()
        model.collectionResyncs.send(model.accountGeneration)
        await viewer.task?.value
        XCTAssertEqual(checked, [100])
        XCTAssertNil(viewer.display)
        XCTAssertNil(viewer.window?.contentView)
        XCTAssertEqual(downloads, 1)
    }

    func testLiveCaptionSupersedesAnOutstandingDetachedOriginalSourceCheck() async throws {
        let model = try await model()
        let source = try post(101)
        let item = row(101)
        GalleryProtocol.history = { request, _ in request.respond(self.page([item])) }
        let viewer = try XCTUnwrap(model.originalWindow(for: .current(source), style: .dark))
        await viewer.task?.value
        let original = try XCTUnwrap(viewer.image?.image)
        let started = expectation(description: "Reconnect source read started")
        var reads = 0
        GalleryProtocol.history = { request, _ in
            reads += 1
            if reads == 1 { started.fulfill() }
            else { request.respond(self.page([item])) }
        }
        model.collectionResyncs.send(model.accountGeneration)
        let first = try XCTUnwrap(viewer.task)
        await fulfillment(of: [started], timeout: 2)
        var edited = item
        edited["message"] = "Fresh caption"
        let fresh = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: edited))
        model.collectionChanges.send(.init(accountGeneration: model.accountGeneration, channelID: 93,
                                           postID: source.id, state: .updated(fresh)))
        await viewer.task?.value
        await first.value
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(viewer.image?.image === original)
        XCTAssertNil(viewer.failure)
    }

    func testDetachedOriginalClosesIfTheFileWasReplacedDuringDisconnection() async throws {
        let model = try await model()
        let post = try post(101)
        var item = row(101)
        GalleryProtocol.history = { request, _ in request.respond(self.page([item])) }
        let viewer = try XCTUnwrap(model.originalWindow(for: .current(post), style: .dark))
        await viewer.task?.value
        XCTAssertNotNil(viewer.display)
        item["file_props"] = ["name": "different.png", "is_image": true, "size": 10]
        model.collectionResyncs.send(model.accountGeneration)
        await viewer.task?.value
        XCTAssertNil(viewer.display)
        XCTAssertNil(viewer.window?.contentView)
    }

    func testDetachedOriginalFollowsReaderSourceWhileLoadingAndAfterDisplay() async throws {
        for isReply in [false, true] {
            let model = try await model()
            func file(_ id: Int, revision: Int, caption: String) -> [String: Any] {
                var item = row(101, thread: isReply ? 100 : 0)
                item["file_props"] = ["id": id, "name": "Photo.png", "is_image": true, "size": 64]
                item["message"] = caption
                item["update_at"] = revision
                return item
            }
            func decode(_ item: [String: Any]) throws -> ChatPost {
                try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: item))
            }
            func setReader(_ post: ChatPost) {
                if isReply { model.replies = [post] } else { model.posts = [post] }
            }
            if isReply { model.threadRoot = try post(100) }
            let originalRow = file(1, revision: 100, caption: "First photo")
            let replacementRow = file(2, revision: 102, caption: "Different photo")
            let original = try decode(originalRow), replacement = try decode(replacementRow)
            var item = originalRow
            GalleryProtocol.history = { request, fields in
                request.respond(self.page(fields["post_id"] == "100" ? [self.row(100)] : [item]))
            }
            var transfers = 0
            var pending: GalleryProtocol?
            let started = expectation(description: "Original download began")
            GalleryProtocol.attachment = { request, _ in
                transfers += 1
                if transfers == 1 { pending = request; started.fulfill() }
                else { request.respond(GalleryProtocol.png, mime: "image/png") }
            }
            defer { GalleryProtocol.attachment = nil }
            setReader(original)
            let first = try XCTUnwrap(model.originalWindow(for: .current(original), style: .dark))
            let loading = try XCTUnwrap(first.task)
            await fulfillment(of: [started], timeout: 2)
            setReader(replacement)
            try XCTUnwrap(pending).respond(GalleryProtocol.png, mime: "image/png")
            await loading.value
            XCTAssertNil(first.display)
            XCTAssertNil(first.window?.contentView)
            XCTAssertNil(model.originalWindow(for: .current(original), style: .dark))
            item = replacementRow
            setReader(original)
            let second = try XCTUnwrap(model.originalWindow(for: .current(replacement), style: .dark))
            await second.task?.value
            let raster = try XCTUnwrap(second.image?.image)
            setReader(try decode(file(2, revision: 103, caption: "Revised caption")))
            await Task.yield()
            XCTAssertTrue(model.originalWindow(for: .current(replacement), style: .dark)?.image?.image === raster)
            setReader(try decode(file(3, revision: 104, caption: "Another replacement")))
            for _ in 0..<50 where second.window?.contentView != nil {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertNil(second.display)
            XCTAssertNil(second.window?.contentView)
            XCTAssertEqual(transfers, 2)
        }
    }

    func testReaderReplacementClosesPendingDocumentAndStaleActionsPreserveNewPreview() async throws {
        let model = try await model()
        let owner = UUID()
        func document(fileID: Int, revision: Int, caption: String) throws -> ChatPost {
            var fields = row(101, thread: 100, image: false)
            fields["file_props"] = ["id": fileID, "name": "Notes.txt", "size": 4]
            fields["update_at"] = revision
            fields["message"] = caption
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let old = try document(fileID: 1, revision: 10, caption: "Old")
        let new = try document(fileID: 2, revision: 11, caption: "New")
        model.threadRoot = try post(100)
        model.replies = [old]
        let started = expectation(description: "Text preview is downloading")
        var reads = 0
        var pending: GalleryProtocol?
        GalleryProtocol.attachment = { request, _ in
            reads += 1
            if reads == 1 { pending = request; started.fulfill() }
            else { request.respond(Data("text".utf8), mime: "text/plain") }
        }
        defer { GalleryProtocol.attachment = nil }
        model.openCollectionDocument(old, owner: UUID())
        let first = try XCTUnwrap(model.documentPreviewTask)
        await fulfillment(of: [started], timeout: 2)
        model.replies = [new]
        if !first.isCancelled { pending?.respond(Data("old!".utf8), mime: "text/plain") }
        await first.value
        XCTAssertTrue(first.isCancelled)
        XCTAssertNil(model.documentPreviewContent)
        XCTAssertNil(model.documentPreviewPost)
        model.openSearchDocument(new, owner: owner)
        await model.documentPreviewTask?.value
        model.replies = [try document(fileID: 2, revision: 12, caption: "Revised")]
        model.openSearchDocument(old, owner: UUID())
        model.openCollectionDocument(old, owner: UUID())
        model.openDocumentPreview(old)
        XCTAssertEqual(model.searchDocumentOwner, owner)
        XCTAssertEqual(model.documentPreviewPost?.message, "Revised")
        guard case .text("text") = model.documentPreviewContent else { return XCTFail("Lost the current preview") }
        XCTAssertEqual(reads, 2)
    }

    func testDetachedOriginalRejectsReplacedFileAndCanRetryTransientRead() async throws {
        let model = try await model()
        let original = try post(101)
        var item = row(101)
        item["file_props"] = ["name": "replacement.png", "is_image": true, "size": 15]
        GalleryProtocol.history = { request, _ in request.respond(self.page([item])) }
        var reads = 0
        GalleryProtocol.attachment = { request, _ in
            reads += 1
            if reads == 1 { request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost)) }
            else { request.respond(GalleryProtocol.png, mime: "image/png") }
        }
        defer { GalleryProtocol.attachment = nil }
        let viewer = try XCTUnwrap(model.originalWindow(for: .current(original), style: .dark))
        await viewer.task?.value
        XCTAssertNil(viewer.display)
        XCTAssertNotNil(viewer.failure)
        XCTAssertEqual(reads, 0)
        item = row(101)
        viewer.reload()
        await viewer.task?.value
        XCTAssertNotNil(viewer.failure)
        viewer.reload()
        await viewer.task?.value
        XCTAssertEqual(reads, 2)
        XCTAssertNotNil(viewer.display)
        XCTAssertNil(viewer.failure)
        model.signOutLocally()
        XCTAssertNil(viewer.display)
        XCTAssertNil(viewer.window?.contentView)
    }

    func testLiveImageJoinsOnlyItsConversationOrReplyGalleryAndKeepsOriginal() async throws {
        for thread in [0, 90] {
            let model = try await model(), current = try post(100, thread: thread)
            model.posts = [current]
            if thread != 0 { model.threadRoot = try post(thread); model.replies = [current] }
            var files = [100: row(100, thread: thread), 101: row(101, thread: thread),
                         104: row(104, thread: thread == 0 ? 90 : 0), 105: row(105, thread: thread, image: false)]
            files[90] = row(90)
            GalleryProtocol.history = { request, fields in
                let id = Int(fields["post_id"] ?? "") ?? 0
                request.respond(self.page(files[id].map { [$0] } ?? []))
            }
            model.openImage(current)
            await model.imageHistoryTask?.value
            await model.imageViewerTask?.value
            model.viewOriginalImage()
            await model.imageViewerTask?.value
            let original = try XCTUnwrap(model.imageViewerImage)
            for id in [104, 105, 101, 101] {
                await deliverImageEvent("client.post.create", id: Int64(id), thread: Int64(files[id]?["thread_id"] as? Int ?? 0), to: model)
            }
            XCTAssertTrue(model.imageViewerImage === original)
            XCTAssertTrue(model.imageViewerOriginal)
            XCTAssertEqual(model.imageViewerPost?.id, 100)
            XCTAssertEqual(model.imageViewerCount, 2)
            XCTAssertTrue(model.canViewNextImage)
            model.moveViewerImage(by: 1)
            XCTAssertEqual(model.imageViewerPost?.id, 101)
            await model.imageViewerTask?.value
        }
    }

    func testLiveImageSurvivesOlderPageResponseWithoutSkippingAnUnloadedRange() async throws {
        let model = try await model(), current = try post(100)
        model.posts = [current]
        let started = expectation(description: "Opening image history")
        var held: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil {
                held = request; started.fulfill()
            } else {
                request.respond(self.page([self.row(Int(fields["post_id"]!)!)]))
            }
        }
        model.openImage(current)
        await fulfillment(of: [started], timeout: 2)
        await deliverImageEvent("client.post.create", id: 102, to: model)
        await deliverImageEvent("client.post.create", id: 103, to: model)
        await deliverImageEvent("client.post.delete", id: 103, to: model)
        held?.respond(page([row(100)]))
        await model.imageHistoryTask?.value
        XCTAssertEqual(model.imageViewerCount, 2)
        XCTAssertTrue(model.imageGalleryContainsSource(postID: 102, channelID: 93))
        XCTAssertFalse(model.imageGalleryContainsSource(postID: 103, channelID: 93))

        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil { request.respond(self.page((100...150).map { self.row($0) })) }
            else { request.respond(self.page([self.row(Int(fields["post_id"]!)!)])) }
        }
        model.openImage(current)
        await model.imageHistoryTask?.value
        await deliverImageEvent("client.post.create", id: 190, to: model)
        XCTAssertFalse(model.imageGalleryContainsSource(postID: 190, channelID: 93))
        for _ in 1..<model.imageViewerCount { model.moveViewerImage(by: 1) }
        XCTAssertEqual(model.imageViewerPost?.id, 150)
        GalleryProtocol.history = { request, fields in
            XCTAssertEqual(fields["post_id"], "150")
            request.respond(self.page([self.row(150), self.row(151), self.row(190)]))
        }
        model.moveViewerImage(by: 1)
        await model.imageHistoryTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, 151)
        await model.imageViewerTask?.value
    }

    func testLiveGalleryGrowthLeavesAdditionalImagesReachableByNormalPaging() async throws {
        for step in [-1, 1] {
            let model = try await model(), current = try post(100)
            model.posts = [current]
            var pageAnchors: [Int] = []
            GalleryProtocol.history = { request, fields in
                let id = Int(fields["post_id"]!)!
                if fields["file_type"] != nil {
                    pageAnchors.append(id)
                    request.respond(self.page(id == 100 ? [self.row(id)] : [self.row(id), self.row(id + step)]))
                } else { request.respond(self.page([self.row(id)])) }
            }
            model.openImage(current)
            await model.imageHistoryTask?.value
            let limit = ChatImageHistoryPage.neighborLimit
            for offset in 1...(limit + 1) {
                await deliverImageEvent("client.post.create", id: Int64(100 + offset * step), to: model)
            }
            XCTAssertEqual(model.imageViewerPost?.id, 100)
            XCTAssertEqual(model.imageViewerCount, limit + 1)
            XCTAssertEqual(pageAnchors, [100])
            for _ in 0...limit { model.moveViewerImage(by: step) }
            await model.imageHistoryTask?.value
            XCTAssertEqual(pageAnchors, [100, 100 + limit * step])
            XCTAssertEqual(model.imageViewerPost?.id, Int64(100 + (limit + 1) * step))
            await model.imageViewerTask?.value
        }
    }

    func testLiveArrivalsDoNotChangeThreadRootFilesOrSearchGalleryMembership() async throws {
        let model = try await model(), root = try post(100)
        model.posts = [root]
        GalleryProtocol.history = { request, fields in
            XCTAssertNil(fields["file_type"])
            request.respond(self.page([self.row(101)]))
        }
        // The conversation has moved past the photo that started the thread.
        model.posts = []
        model.threadRoot = root
        model.openImage(root)
        await deliverImageEvent("client.post.create", id: 101, to: model)
        XCTAssertEqual(model.imageViewerCount, 1)
        XCTAssertFalse(model.canViewNextImage)
        model.closeThread()
        model.openLibraryImage(root, context: [root])
        await deliverImageEvent("client.post.create", id: 101, to: model)
        XCTAssertEqual(model.imageViewerCount, 1)
        model.openSearchImage(root, context: [root], owner: UUID())
        await deliverImageEvent("client.post.create", id: 101, to: model)
        XCTAssertEqual(model.imageViewerCount, 1)
        await model.imageViewerTask?.value
    }

    func testReconnectKeepsDecodedTimelineImageAndRefreshesItsCaption() async throws {
        let model = try await model()
        let first = row(100), second = row(101)
        GalleryProtocol.history = { request, _ in request.respond(self.page([first, second])) }
        model.loadSelection()
        await model.historyTask?.value
        model.draft = "Unsent main draft"
        model.openImage(try XCTUnwrap(model.posts.first))
        await model.imageHistoryTask?.value
        await model.imageViewerTask?.value
        let image = try XCTUnwrap(model.imageViewerImage)
        var edited = first
        edited["message"] = "Updated image caption"
        var exactReads = 0
        GalleryProtocol.history = { request, fields in
            let exact = fields["post_id"] == "100" && fields["prev_count"] == "0" && fields["next_count"] == "0"
            if exact { exactReads += 1 }
            request.respond(self.page(exact ? [edited] : [edited, second]))
        }
        model.refreshMessages()
        await model.historyTask?.value
        XCTAssertTrue(model.imageViewerImage === image)
        XCTAssertEqual(model.imageViewerPost?.message, "Updated image caption")
        XCTAssertEqual(model.imageViewerPosition, 1)
        XCTAssertTrue(model.canViewNextImage)
        XCTAssertEqual(model.draft, "Unsent main draft")
        XCTAssertEqual(exactReads, 1)
    }

    func testReconnectReplacesMissingGalleryNeighborsAndFindsNewImagesInTheSameReader() async throws {
        for inThread in [false, true] {
            let model = try await model()
            let root = row(90), thread = inThread ? 90 : 0
            let current = row(100, thread: thread), removed = row(99, thread: thread), added = row(101, thread: thread)
            var neighbors = [removed, current]
            var galleryReads = 0
            GalleryProtocol.history = { request, fields in
                if fields["file_type"] != nil {
                    galleryReads += 1
                    XCTAssertEqual(fields["post_id"], "100")
                    XCTAssertEqual(fields["thread_id"], inThread ? "90" : nil)
                    request.respond(self.page(neighbors))
                } else if fields["post_id"] == "100" && fields["prev_count"] == "0" && fields["next_count"] == "0" {
                    request.respond(self.page([current]))
                } else {
                    request.respond(self.page(inThread && fields["thread_id"] == nil ? [root] : neighbors))
                }
            }
            model.loadSelection()
            await model.historyTask?.value
            if inThread { await model.openThread(try XCTUnwrap(model.posts.first), around: 100) }
            model.openImage(try XCTUnwrap((inThread ? model.replies : model.posts).last))
            await model.imageViewerTask?.value
            await model.imageHistoryTask?.value
            let image = try XCTUnwrap(model.imageViewerImage)
            XCTAssertTrue(model.canViewPreviousImage)
            XCTAssertFalse(model.canViewNextImage)

            neighbors = [current, added]
            model.resyncAfterConnection()
            await model.historyTask?.value
            await model.imageHistoryTask?.value
            XCTAssertEqual(galleryReads, 2)
            XCTAssertEqual(model.imageViewerCount, 2)
            XCTAssertFalse(model.imageGalleryContainsSource(postID: 99, channelID: 93))
            XCTAssertTrue(model.imageViewerImage === image)
            XCTAssertFalse(model.canViewPreviousImage)
            XCTAssertTrue(model.canViewNextImage)
            model.moveViewerImage(by: 1)
            XCTAssertEqual(model.imageViewerPost?.id, 101)
            await model.imageViewerTask?.value
        }
    }

    func testFailedGalleryRefreshCanRetryWithoutReloadingTheDisplayedImage() async throws {
        let model = try await model()
        let current = row(100), added = row(102)
        var failPage = false, addNeighbor = false
        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil && failPage {
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
            } else {
                request.respond(self.page(fields["file_type"] != nil && addNeighbor ? [current, added] : [current]))
            }
        }
        model.loadSelection()
        await model.historyTask?.value
        model.openImage(try XCTUnwrap(model.posts.first))
        await model.imageViewerTask?.value
        await model.imageHistoryTask?.value
        let image = try XCTUnwrap(model.imageViewerImage)
        failPage = true
        model.refreshMessages()
        await model.historyTask?.value
        await model.imageHistoryTask?.value
        XCTAssertNotNil(model.imageHistoryError)
        XCTAssertTrue(model.imageViewerImage === image)
        failPage = false
        addNeighbor = true
        model.retryImageHistory()
        await model.imageHistoryTask?.value
        XCTAssertNil(model.imageHistoryError)
        XCTAssertEqual(model.imageViewerCount, 2)
        XCTAssertTrue(model.imageGalleryContainsSource(postID: 102, channelID: 93))
        XCTAssertTrue(model.imageViewerImage === image)
    }

    func testGalleryReconnectHonorsNextPageRequestedDuringSourceCheck() async throws {
        let model = try await model()
        let current = row(100)
        let paging = expectation(description: "Edge prefetch")
        var edge: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil && fields["prev_count"] == "0" {
                XCTAssertEqual(fields["post_id"], "150")
                edge = request
                paging.fulfill()
            } else {
                request.respond(self.page(fields["file_type"] == nil ? [current] : (100...150).map { self.row($0) }))
            }
        }
        model.loadSelection()
        await model.historyTask?.value
        model.openImage(try XCTUnwrap(model.posts.first))
        await model.imageHistoryTask?.value
        for _ in 0..<50 { model.moveViewerImage(by: 1) }
        await fulfillment(of: [paging], timeout: 2)
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, 150)

        let checking = expectation(description: "Checking the selected image")
        var exact: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil {
                XCTFail("The pending gallery page should handle the next arrow")
                request.respond(self.page([self.row(150)]))
            } else if fields["prev_count"] == "0" && fields["next_count"] == "0" {
                exact = request; checking.fulfill()
            } else { request.respond(self.page([self.row(150)])) }
        }
        model.refreshMessages()
        await fulfillment(of: [checking], timeout: 2)
        model.moveViewerImage(by: 1)
        XCTAssertFalse(model.canViewNextImage)
        exact?.respond(page([row(150)]))
        await model.historyTask?.value
        edge?.respond(page([row(150), row(151)]))
        await model.imageHistoryTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, 151)
        XCTAssertNil(model.imageHistoryError)
        await model.imageViewerTask?.value
    }

    func testRefreshingLibraryAndSearchViewersKeepsTheirOwnResultOrder() async throws {
        let model = try await model()
        let first = try post(102), second = try post(100), owner = UUID()
        GalleryProtocol.history = { request, fields in
            XCTAssertNil(fields["file_type"], "Collection ordering belongs to the collection")
            request.respond(self.page([self.row(102)]))
        }
        model.loadSelection()
        await model.historyTask?.value
        for inSearch in [false, true] {
            if inSearch { model.openSearchImage(first, context: [first, second], owner: owner) }
            else { model.openLibraryImage(first, context: [first, second]) }
            await model.imageViewerTask?.value
            model.refreshMessages()
            await model.historyTask?.value
            await model.imageHistoryTask?.value
            XCTAssertEqual(model.imageViewerPosition, 1)
            XCTAssertEqual(model.imageViewerCount, 2)
            model.moveViewerImage(by: 1)
            XCTAssertEqual(model.imageViewerPost?.id, 100)
            await model.imageViewerTask?.value
        }
    }

    func testReconnectKeepsReadableDocumentAndClosesItWhenTheSourceChanges() async throws {
        let model = try await model()
        var file = row(101, image: false)
        file["file_props"] = ["name":"notes.txt","size":5,"is_image":false,"type":"text/plain"]
        GalleryProtocol.fileContents = Data("Notes".utf8)
        defer { GalleryProtocol.fileContents = nil }
        GalleryProtocol.history = { request, _ in request.respond(self.page([file])) }
        model.loadSelection()
        await model.historyTask?.value
        model.openDocumentPreview(try XCTUnwrap(model.posts.first))
        await model.documentPreviewTask?.value
        file["message"] = "New document caption"
        file["file_props"] = ["name":"notes.txt","size":5,"type":" TEXT/PLAIN; charset=utf-8 ","is_snippet":false]
        model.refreshMessages()
        await model.historyTask?.value
        guard case .text(let contents) = model.documentPreviewContent else { return XCTFail("The document closed during reconnect") }
        XCTAssertEqual(contents, "Notes")
        XCTAssertEqual(model.documentPreviewPost?.message, "New document caption")
        file["file_props"] = ["name":"replacement.txt","size":5,"is_image":false,"type":"text/plain"]
        model.refreshMessages()
        await model.historyTask?.value
        XCTAssertNil(model.documentPreviewPost)
        XCTAssertNil(model.documentPreviewContent)
    }

    func testAttachmentReconnectDistinguishesTransportLossFromDeniedOrMissingSource() async throws {
        let model = try await model()
        let file = row(100)
        var failure = ""
        GalleryProtocol.history = { request, fields in
            let exact = fields["prev_count"] == "0" && fields["next_count"] == "0"
            if exact && failure == "offline" {
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
            } else if (exact && failure == "denied") || (fields["post_id"] == nil && failure == "historyDenied") {
                request.respond(Data(#"{"success":false,"error":{"code":105}}"#.utf8))
            } else { request.respond(self.page(exact && failure == "gone" ? [] : [file])) }
        }
        model.loadSelection()
        await model.historyTask?.value
        for reason in ["denied","gone","historyDenied"] {
            let source = try XCTUnwrap(model.posts.first)
            model.openImage(source)
            await model.imageHistoryTask?.value
            await model.imageViewerTask?.value
            let pixels = try XCTUnwrap(model.imageViewerImage)
            failure = "offline"
            model.refreshMessages()
            await model.historyTask?.value
            XCTAssertTrue(model.imageViewerImage === pixels)
            failure = reason
            model.refreshMessages()
            await model.historyTask?.value
            XCTAssertNil(model.imageViewerImage, reason)
            XCTAssertNil(model.imageViewerPost, reason)
            failure = ""
        }
    }

    func testLoadingOriginalDuringReconnectAppliesTheSourceCheckToTheDisplayedImage() async throws {
        let model = try await model()
        let file = row(100)
        GalleryProtocol.history = { request, _ in request.respond(self.page([file])) }
        model.loadSelection()
        await model.historyTask?.value
        model.openImage(try XCTUnwrap(model.posts.first))
        await model.imageHistoryTask?.value
        await model.imageViewerTask?.value
        XCTAssertNotNil(model.imageViewerImage)

        let checking = expectation(description: "Checking the selected image")
        var held: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["prev_count"] == "0" && fields["next_count"] == "0" {
                held = request
                checking.fulfill()
            } else { request.respond(self.page([file])) }
        }
        model.refreshMessages()
        await fulfillment(of: [checking], timeout: 2)
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        XCTAssertTrue(model.imageViewerOriginal)
        try XCTUnwrap(held).respond(page([]))
        await model.historyTask?.value
        XCTAssertNil(model.imageViewerPost)
        XCTAssertNil(model.imageViewerImage)
        XCTAssertEqual(model.error, "Message no longer available")
    }

    func testRetryingDocumentDuringReconnectAppliesTheSourceCheckToTheRetriedFile() async throws {
        let model = try await model()
        var file = row(101, image: false)
        file["file_props"] = ["name":"notes.txt", "size":5, "type":"text/plain"]
        GalleryProtocol.history = { request, _ in request.respond(self.page([file])) }
        GalleryProtocol.attachment = { request, _ in
            request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
        }
        defer { GalleryProtocol.attachment = nil }
        model.loadSelection()
        await model.historyTask?.value
        model.openDocumentPreview(try XCTUnwrap(model.posts.first))
        await model.documentPreviewTask?.value
        XCTAssertNotNil(model.documentPreviewError)

        let checking = expectation(description: "Checking the selected document")
        var held: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["prev_count"] == "0" && fields["next_count"] == "0" {
                held = request
                checking.fulfill()
            } else { request.respond(self.page([file])) }
        }
        model.refreshMessages()
        await fulfillment(of: [checking], timeout: 2)
        GalleryProtocol.attachment = { request, _ in request.respond(Data("Notes".utf8), mime: "text/plain") }
        model.retryDocumentPreview()
        await model.documentPreviewTask?.value
        XCTAssertNotNil(model.documentPreviewContent)
        try XCTUnwrap(held).respond(page([]))
        await model.historyTask?.value
        XCTAssertNil(model.documentPreviewPost)
        XCTAssertNil(model.documentPreviewContent)
        XCTAssertEqual(model.error, "Message no longer available")
    }

    func testLateAttachmentReconnectCannotDismissAnotherImageOrAReopenedViewer() async throws {
        let model = try await model()
        let files = [row(100), row(101)]
        for reopen in [false, true] {
            GalleryProtocol.history = { request, _ in request.respond(self.page(files)) }
            model.loadSelection()
            await model.historyTask?.value
            let source = try XCTUnwrap(model.posts.first)
            model.openImage(source)
            await model.imageHistoryTask?.value
            await model.imageViewerTask?.value
            let started = expectation(description: "Held viewer source check")
            var held: GalleryProtocol?
            GalleryProtocol.history = { request, fields in
                if fields["prev_count"] == "0" && fields["next_count"] == "0" {
                    held = request; started.fulfill()
                } else { request.respond(self.page(files)) }
            }
            model.refreshMessages()
            await fulfillment(of: [started], timeout: 2)
            if reopen { model.closeImageViewer(); model.openImage(source) }
            else { model.moveViewerImage(by: 1) }
            await model.imageViewerTask?.value
            let replacement = try XCTUnwrap(model.imageViewerImage)
            held?.respond(self.page([]))
            await model.historyTask?.value
            XCTAssertTrue(model.imageViewerImage === replacement)
            XCTAssertEqual(model.imageViewerPost?.id, reopen ? 100 : 101)
            XCTAssertNil(model.error)
        }
    }

    func testLiveAttachmentEditWinsOverHeldReconnectLookup() async throws {
        let model = try await model()
        let source = row(101)
        GalleryProtocol.history = { request, _ in request.respond(self.page([source])) }
        model.loadSelection()
        await model.historyTask?.value
        model.openImage(try XCTUnwrap(model.posts.first))
        await model.imageHistoryTask?.value
        await model.imageViewerTask?.value
        let started = expectation(description: "Exact attachment read")
        var held: GalleryProtocol?
        var edit = source
        edit["message"] = "Edited during reconnect"
        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil {
                request.respond(self.page([source, self.row(102)]))
            } else if fields["prev_count"] == "0" && fields["next_count"] == "0" && held == nil {
                held = request; started.fulfill()
            } else { request.respond(self.page(fields["post_id"] == nil ? [source] : [edit])) }
        }
        model.refreshMessages()
        await fulfillment(of: [started], timeout: 2)
        model.handleLiveEvent(.init(name: "client.post.update", payload: .object(["channel_id": .integer(93), "post_id": .integer(101)])))
        for task in Array(model.eventTasks.values) { await task.value }
        held?.respond(self.page([]))
        await model.historyTask?.value
        await model.imageHistoryTask?.value
        XCTAssertTrue(model.canViewNextImage)
        XCTAssertEqual(model.imageViewerPost?.message, "Edited during reconnect")
        XCTAssertNotNil(model.imageViewerImage)
    }

    func testLosingChannelMembershipDuringSourceCheckReleasesDocument() async throws {
        let model = try await model()
        var file = row(101, image: false)
        file["file_props"] = ["name":"notes.txt","size":5,"is_image":false]
        GalleryProtocol.fileContents = Data("Notes".utf8)
        defer { GalleryProtocol.fileContents = nil }
        GalleryProtocol.history = { request, _ in request.respond(self.page([file])) }
        model.loadSelection()
        await model.historyTask?.value
        model.openDocumentPreview(try XCTUnwrap(model.posts.first))
        await model.documentPreviewTask?.value
        let started = expectation(description: "Held source check")
        var held: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["prev_count"] == "0" && fields["next_count"] == "0" { held = request; started.fulfill() }
            else { request.respond(self.page([file])) }
        }
        model.refreshMessages()
        await fulfillment(of: [started], timeout: 2)
        model.channels = [try searchChannel(93, overrides: ["is_joined": false])]
        XCTAssertNil(model.documentPreviewContent)
        held?.respond(self.page([file]))
        await model.historyTask?.value
        XCTAssertNil(model.documentPreviewPost)
        XCTAssertNil(model.documentPreviewContent)
    }

    func testFilesDocumentShortcutOpensItsSourceAndKeepsTheConversationDraft() async throws {
        let model = try await model()
        let bytes = Data("Text from the Files collection".utf8)
        GalleryProtocol.fileContents = bytes
        defer { GalleryProtocol.fileContents = nil }
        var file = row(415,image:false)
        file["file_props"] = ["name":"collection.txt","is_image":false,"size":bytes.count]
        let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:file))
        let history = page([row(414),file,row(416)])
        GalleryProtocol.history = { request,_ in request.respond(history) }
        model.draft = "Unsent draft in this conversation"
        model.openDocumentPreview(post)
        await model.documentPreviewTask?.value
        guard case .text(let contents) = model.documentPreviewContent else { return XCTFail("The Files text preview did not load") }
        XCTAssertEqual(contents,String(decoding:bytes,as:UTF8.self))
        var dismissals = 0
        let host = NSHostingView(rootView:NativeDocumentPreview(model:model,didJumpToSource:{ dismissals += 1 }))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:880,height:620),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil;window.close() }
        host.layoutSubtreeIfNeeded()
        let key = try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:38,keyDown:true))
        key.flags = [.maskCommand,.maskShift]
        let jump = try XCTUnwrap(NSEvent(cgEvent:key))
        let editor = UUID()
        model.beginMessageEditing(owner:editor)
        _ = host.performKeyEquivalent(with:jump)
        XCTAssertEqual(dismissals,0)
        XCTAssertEqual(model.documentPreviewPost?.id,415)
        model.endMessageEditing(owner:editor)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.performKeyEquivalent(with:jump))
        for _ in 0..<100 where model.scrollPostID != 415 { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertEqual(dismissals,1)
        XCTAssertNil(model.documentPreviewPost)
        XCTAssertEqual(model.posts.map(\.id),[414,415,416])
        XCTAssertEqual(model.scrollPostID,415)
        XCTAssertEqual(model.draft,"Unsent draft in this conversation")
        XCTAssertFalse(window.isVisible)
    }

    func testShortAnimationFramesMatchBrowserTimingInThumbnailsAndOriginals() async throws {
        let expected = [0.100, 0.100, 0.011, 0.020, 0.240]
        for ext in ["apng", "webp"] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "ShortFrameDelays", withExtension: ext, subdirectory: "Fixtures"))
            let data = try Data(contentsOf: url)
            let inline = await NativeInlineImagePreview.load(data)
            let viewer = try await NativeViewerImage.load(data, original: true)
            for image in [inline?.image, viewer?.image] {
                let frames = try XCTUnwrap(image?.playbackFrames?.frames)
                XCTAssertEqual(frames.count, expected.count, ext)
                for (frame, duration) in zip(frames, expected) {
                    XCTAssertEqual(frame.duration, duration, accuracy: 0.00001, ext)
                }
            }
        }
    }

    func testFilesGalleryAndInlineThumbnailRetainAnimationAndSaveOriginalBytes() async throws {
        let model = try await model()
        _ = NSApplication.shared
        defer { GalleryProtocol.fileContents = nil }
        for (index,ext) in ["apng","webp","png","gif"].enumerated() {
            let fixtureExtension = ext == "png" ? "apng" : ext
            let url = try XCTUnwrap(Bundle.module.url(forResource:"GalleryMotion",withExtension:fixtureExtension,subdirectory:"Fixtures"))
            let data = try Data(contentsOf:url)
            GalleryProtocol.fileContents = data
            var row = row(100+index)
            row["file_props"] = ["name":"Motion."+ext,"size":data.count,"is_image":true,"type":ext == "png" ? "image/apng" : ""]
            let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row))
            model.openLibraryImage(post,context:[post])
            await model.imageViewerTask?.value
            XCTAssertEqual(model.imageViewerFrameCount,2,ext)
            XCTAssertTrue(model.imageViewerOriginal,ext)
            let thumbnail = await model.thumbnail(for:post)
            let inline = try XCTUnwrap(thumbnail)
            XCTAssertEqual(NativeInlineImagePreview.frameCount(inline),2,ext)
            let original = try XCTUnwrap(model.imageViewerImage)
            for image in [original,inline] {
                let sequence = try XCTUnwrap(image.playbackFrames)
                XCTAssertEqual(sequence.loopCount,3,ext)
                XCTAssertEqual(sequence.frames.count,2,ext)
                for (frame,delay) in [(0,0.4),(1,0.65)] {
                    let sample = sequence.frames[frame]
                    XCTAssertEqual(sample.duration,delay,accuracy:0.02,ext)
                    let rep = NSBitmapImageRep(cgImage:try XCTUnwrap(sample.image.cgImage(forProposedRect:nil,context:nil,hints:nil)))
                    let colour = try XCTUnwrap(rep.colorAt(x:12,y:16)?.usingColorSpace(.sRGB))
                    XCTAssertEqual(colour.greenComponent > colour.redComponent,frame == 0,ext)
                    XCTAssertEqual(rep.colorAt(x:0,y:0)?.alphaComponent,0,ext)
                    XCTAssertEqual(rep.colorAt(x:6,y:16)?.alphaComponent,frame == 0 ? 1 : 0,ext)
                    XCTAssertEqual(rep.colorAt(x:38,y:16)?.alphaComponent,frame == 0 ? 0 : 1,ext)
                }
            }
            let saved = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
            defer { try? FileManager.default.removeItem(at:saved) }
            await model.saveAttachment(post,chooseDestination:{ _ in saved })
            XCTAssertEqual(try Data(contentsOf:saved),data,ext)
        }
    }

    func testAnimatedPNGWithSeparatePosterStartsOnItsFirstAnimationFrame() async throws {
        let model = try await model()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "SeparatePoster", withExtension: "apng", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        GalleryProtocol.fileContents = data
        defer { GalleryProtocol.fileContents = nil }
        var item = row(100)
        item["file_props"] = ["name": "Artwork.apng", "size": data.count, "is_image": true, "type": "image/apng"]
        let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: item))
        model.openLibraryImage(post, context: [post])
        await model.imageViewerTask?.value
        let inline = await model.thumbnail(for: post)
        for image in [inline, model.imageViewerImage] {
            let animation = try XCTUnwrap(image?.playbackFrames)
            XCTAssertEqual(animation.loopCount, 2)
            XCTAssertEqual(animation.frames.map(\.duration), [0.25, 0.25])
            for (index, frame) in animation.frames.enumerated() {
                let cg = try XCTUnwrap(frame.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                let bitmap = NSBitmapImageRep(cgImage: cg)
                let left = try XCTUnwrap(bitmap.colorAt(x: 8, y: 16)?.usingColorSpace(.sRGB))
                let right = try XCTUnwrap(bitmap.colorAt(x: 36, y: 16)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(left.greenComponent, 0.9)
                if index == 0 {
                    XCTAssertEqual(right.alphaComponent, 0, "The separate red poster must not appear behind the first frame")
                } else {
                    XCTAssertGreaterThan(right.blueComponent, 0.9)
                    XCTAssertEqual(right.alphaComponent, 1)
                }
            }
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        await model.saveAttachment(post, chooseDestination: { _ in destination })
        XCTAssertEqual(try Data(contentsOf: destination), data)
    }

    func testHidingInlineLinkCardsKeepsPhotoAndLibraryImagesAcrossSettingUpdates() async throws {
        let model = try await model()
        let photo = try post(123)
        let link = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":124,"channel_id":93,"creator_id":10,"create_at":124,"type":"normal","message":"Link","url_props":[{"url":"https://example.test/page","image":"https://example.test/cover.png"}]}"#.utf8))
        model.posts = [photo, link]
        let entry = try XCTUnwrap(ChatLinkLibrary.entries([link]).first)
        func update(_ hidden: Bool) {
            model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["hide_post_url_preview": .bool(hidden)])))
        }

        update(false)
        let thumbnail = await model.thumbnail(for: photo)
        let library = await model.libraryLinkImage(entry)
        let card = await model.linkPreviewImage(for: link, preview: entry.preview)
        XCTAssertNotNil(thumbnail)
        XCTAssertNotNil(library)
        XCTAssertNotNil(card)
        for _ in 0..<2 {
            update(true)
            XCTAssertTrue(model.linkPreviews(for: link).isEmpty)
            XCTAssertTrue(model.cachedThumbnail(for: photo) === thumbnail)
            let visibleLibraryImage = await model.libraryLinkImage(entry)
            XCTAssertTrue(visibleLibraryImage === library)
            let hiddenCardImage = await model.linkPreviewImage(for: link, preview: entry.preview)
            XCTAssertNil(hiddenCardImage)
        }
        update(false)
        let refreshed = await model.linkPreviewImage(for: link, preview: entry.preview)
        XCTAssertNotNil(refreshed)
        XCTAssertFalse(refreshed === card)
    }

    func testOnDemandAnimatedPNGThumbnailPreservesTheFirstFramesTransparentSubrectangle() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "SeparatePosterLong", withExtension: "apng", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let original = try XCTUnwrap(NativeViewerImage.decodeForDisplay(data, original: true))
        XCTAssertFalse(original.isFallbackPreview)
        XCTAssertEqual(original.frameCount, 241)
        let inline = try XCTUnwrap(NativeInlineImagePreview.decode(data))
        XCTAssertEqual(NativeInlineImagePreview.frameCount(inline), 241)
        let small = try XCTUnwrap(NativeImagePreview.decode(data, maximumPixelSize: 24))
        for (image, width) in [(original.image, 48), (inline, 48), (small, 24)] {
            let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let bitmap = NSBitmapImageRep(cgImage: cg)
            XCTAssertEqual(bitmap.pixelsWide, width)
            XCTAssertEqual(bitmap.pixelsHigh, width * 2 / 3)
            let left = try XCTUnwrap(bitmap.colorAt(x: width / 4, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(left.greenComponent, 0.9)
            XCTAssertEqual(bitmap.colorAt(x: 3 * width / 4, y: bitmap.pixelsHigh / 2)?.alphaComponent, 0)
        }
    }

    func testLongAPNGGalleryKeepsTheFirstFrameStillUntilPlayUnderReduceMotion() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "SeparatePosterLong", withExtension: "apng", subdirectory: "Fixtures"))
        let bytes = try Data(contentsOf: url)
        GalleryProtocol.fileContents = bytes
        defer { GalleryProtocol.fileContents = nil }
        let model = try await model()
        var item = row(100)
        item["file_props"] = ["name": "Disposal.apng", "size": bytes.count, "is_image": true]
        let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: item))
        model.openLibraryImage(post, context: [post])
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerFrameCount, 241)
        let host = NSHostingView(rootView: NativeImageViewer(model: model).environment(\._accessibilityReduceMotion, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 540), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        func raster(in view: NSView) -> NativePlaybackImageView? {
            if let raster = view as? NativePlaybackImageView, raster.image === model.imageViewerImage { return raster }
            return view.subviews.lazy.compactMap { raster(in: $0) }.first
        }
        let view = try XCTUnwrap(raster(in: host))
        func isBlue() throws -> Bool {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let swatch = try XCTUnwrap(bitmap.colorAt(x: 3 * bitmap.pixelsWide / 4, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return swatch.alphaComponent > 0.8 && swatch.blueComponent > swatch.greenComponent + 0.3
        }
        func waitForBlue(_ expected: Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while try isBlue() != expected, ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(try isBlue(), expected)
        }
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(375))
        XCTAssertFalse(try isBlue())
        XCTAssertTrue(host.performKeyEquivalent(with: space))
        try await waitForBlue(true)
        model.closeImageViewer()
        XCTAssertNil(model.imageViewerImage)
    }

    func testAnimatedGalleryFallsBackToXLThenRetriesTheOriginal() async throws {
        let model = try await model()
        var item = row(100)
        item["file_props"] = ["name":"Artwork.webp", "is_image":true]
        let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject:item))
        let url = try XCTUnwrap(Bundle.module.url(forResource:"GalleryMotion", withExtension:"webp", subdirectory:"Fixtures"))
        let animation = try Data(contentsOf:url)
        defer { GalleryProtocol.attachment = nil }
        for failure in ["undecodable", "size", "offline", "rejected"] {
            var requests: [String] = []
            var recover = false
            GalleryProtocol.attachment = { request, fields in
                let method = fields["method"] ?? ""
                requests.append(method)
                if method == "thumbnail" {
                    XCTAssertEqual(fields["type"], "\"XL\"")
                    request.respond(GalleryProtocol.png, mime:"image/png")
                } else if recover {
                    request.respond(animation, mime:"image/webp")
                } else {
                    switch failure {
                    case "size":
                        let headers = ["Content-Disposition":"attachment", "Content-Length":String(NativeViewerImage.maximumBytes + 1)]
                        let response = HTTPURLResponse(url:request.request.url!, statusCode:200, httpVersion:nil, headerFields:headers)!
                        request.client?.urlProtocol(request, didReceive:response, cacheStoragePolicy:.notAllowed)
                        request.client?.urlProtocolDidFinishLoading(request)
                    case "offline":
                        request.client?.urlProtocol(request, didFailWithError:URLError(.networkConnectionLost))
                    case "rejected":
                        request.respond(Data("{}".utf8))
                    default:
                        request.respond(Data("invalid image".utf8), mime:"image/webp")
                    }
                }
            }
            model.openLibraryImage(post, context:[post])
            await model.imageViewerTask?.value
            if failure == "rejected" {
                XCTAssertEqual(requests, ["get"])
                XCTAssertNil(model.imageViewerImage)
                XCTAssertNotNil(model.imageViewerError)
                continue
            }
            XCTAssertEqual(requests, ["get", "thumbnail"], failure)
            XCTAssertEqual(model.imageViewerImage?.size, NSSize(width:2,height:2), failure)
            XCTAssertEqual(model.imageViewerQuality, .preview, failure)
            XCTAssertNotNil(model.imageViewerError, failure)
            recover = true
            model.viewOriginalImage()
            await model.imageViewerTask?.value
            XCTAssertEqual(requests, ["get", "thumbnail", "get"], failure)
            XCTAssertEqual(model.imageViewerQuality, .original)
            XCTAssertEqual(model.imageViewerFrameCount, 2)
            XCTAssertNil(model.imageViewerError)
        }
    }

    func testReplacedOrInaccessibleOriginalDoesNotStartXLRecovery() async throws {
        for revokeMembership in [false, true] {
            let model = try await model()
            var item = row(100)
            func photo(fileID: Int) throws -> ChatPost {
                item["file_props"] = ["id":fileID, "name":"Artwork.gif", "is_image":true]
                return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject:item))
            }
            let original = try photo(fileID:11)
            model.posts = [original]
            let started = expectation(description:"Original image request held")
            var held: GalleryProtocol?
            var requests: [String] = []
            GalleryProtocol.attachment = { request, fields in
                let method = fields["method"] ?? ""
                requests.append(method)
                if method == "get" { held = request; started.fulfill() }
                else { request.respond(GalleryProtocol.png, mime:"image/png") }
            }
            defer { GalleryProtocol.attachment = nil }
            model.openLibraryImage(original, context:[original])
            let read = model.imageViewerTask
            await fulfillment(of:[started], timeout:3)
            if revokeMembership {
                model.channels = []
            } else {
                item["update_at"] = 110
                model.posts = [try photo(fileID:12)]
            }
            try XCTUnwrap(held).respond(Data("invalid original".utf8), mime:"image/gif")
            await read?.value
            XCTAssertEqual(requests, ["get"])
            XCTAssertNil(model.imageViewerImage)
            XCTAssertNil(model.imageViewerPost)
        }
    }

    func testNavigatingAwayWhileXLRecoveryIsPendingKeepsTheNewPhoto() async throws {
        let model = try await model(), next = try post(101)
        var item = row(100)
        item["file_props"] = ["name":"Original.gif", "is_image":true]
        let first = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject:item))
        let pending = expectation(description:"XL preview requested after unreadable original")
        GalleryProtocol.attachment = { request, fields in
            if fields["post_id"] == "101" {
                request.respond(GalleryProtocol.png, mime:"image/png")
            } else if fields["method"] == "get" {
                request.respond(Data("invalid".utf8), mime:"image/gif")
            } else {
                pending.fulfill()
            }
        }
        defer { GalleryProtocol.attachment = nil }
        model.openLibraryImage(first, context:[first,next])
        let old = model.imageViewerTask
        await fulfillment(of:[pending], timeout:3)
        model.moveViewerImage(by:1)
        await model.imageViewerTask?.value
        await old?.value
        XCTAssertEqual(model.imageViewerPost?.id, next.id)
        XCTAssertNotNil(model.imageViewerImage)
        XCTAssertNil(model.imageViewerError)
        XCTAssertFalse(model.imageViewerLoading)
    }

    func testGalleryArrowsLoadAnimatedMediaTypesWithoutFilenameExtensions() async throws {
        _ = NSApplication.shared
        let model = try await model()
        let formats = [("image/gif","gif"),("IMAGE/WEBP","webp"),("image/apng; profile=test","apng"),
                       ("GIF","gif"),("webp","webp"),("apng","apng")]
        let items = try (formats + [("image/png","png")]).enumerated().map { index,format in
            var item = row(100 + index)
            item["file_props"] = ["name":"Artwork \(index)","size":512,"is_image":true,"type":format.0]
            return try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:item))
        }
        let originals = try formats.map { format in
            try Data(contentsOf:XCTUnwrap(Bundle.module.url(forResource:"GalleryMotion",withExtension:format.1,subdirectory:"Fixtures")))
        }
        let thumbnail = GalleryProtocol.png
        var requests: [String] = []
        GalleryProtocol.attachment = { request,fields in
            let method = fields["method"] ?? "", id = Int(fields["post_id"] ?? "") ?? -1
            requests.append("\(id) \(method)")
            let index = id - 100
            if method == "get", originals.indices.contains(index) {
                let ext = formats[index].1
                request.respond(originals[index],mime:ext == "apng" ? "image/png" : "image/" + ext)
            } else { request.respond(thumbnail,mime:"image/png") }
        }
        defer { GalleryProtocol.attachment = nil }
        model.openLibraryImage(items[0],context:items)
        let host = NSHostingView(rootView:NativeImageViewer(model:model))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:780,height:560),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil;window.close() }
        func key(_ characters:String, _ code:UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,
                context:nil,characters:characters,charactersIgnoringModifiers:characters,isARepeat:false,keyCode:code))
        }
        let next = try key("\u{f703}",124), previous = try key("\u{f702}",123)
        let order = Array(items.indices) + [formats.count - 1]
        for (step,index) in order.enumerated() {
            if step > 0 { XCTAssertTrue(host.performKeyEquivalent(with:step == order.count - 1 ? previous : next)) }
            await model.imageViewerTask?.value
            host.layoutSubtreeIfNeeded()
            let animated = index < formats.count
            XCTAssertEqual(model.imageViewerPost?.id,items[index].id)
            XCTAssertEqual(model.imageViewerFrameCount,animated ? 2 : 1)
            XCTAssertEqual(model.imageViewerOriginal,animated)
            XCTAssertEqual(requests.last,"\(items[index].id) \(animated ? "get" : "thumbnail")")
        }
        XCTAssertEqual(requests.count,order.count)
        XCTAssertFalse(window.isVisible)
    }

    func testLongPhotoCaptionScrollsIndependentlyAndLeavesWhenTheNextPhotoOpens() async throws {
        _ = NSApplication.shared
        let model = try await model()
        var item = row(101)
        item["message"] = (1...20).map { "Caption line \($0)" }.joined(separator: "\n")
        let long = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: item))
        let next = try post(102)
        model.openLibraryImage(long, context: [long, next])
        await model.imageViewerTask?.value

        let host = NSHostingView(rootView: NativeImageViewer(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 720, height: 540),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func captionScroller(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               scroll.bounds.height <= 100, document.bounds.height > scroll.bounds.height + 100 {
                return scroll
            }
            return view.subviews.lazy.compactMap { captionScroller(in: $0) }.first
        }

        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(captionScroller(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        model.moveViewerImage(by: 1)
        await model.imageViewerTask?.value
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.imageViewerPost?.id, next.id)
        XCTAssertNil(captionScroller(in: host))
    }

    func testWebPGalleryPaintsVariableDurationFramesAndReplaysAfterItsFinalLoop() async throws {
        try await checkFiniteGalleryPlayback(fileExtension:"webp")
    }

    func testGIFGalleryPaintsVariableDurationFramesAndReplaysAfterItsFinalLoop() async throws {
        try await checkFiniteGalleryPlayback(fileExtension:"gif")
    }

    private func checkFiniteGalleryPlayback(fileExtension: String) async throws {
        _ = NSApplication.shared
        let model = try await model()
        let file = try XCTUnwrap(Bundle.module.url(forResource:"GalleryMotion",withExtension:fileExtension,subdirectory:"Fixtures"))
        let bytes = try Data(contentsOf:file)
        GalleryProtocol.fileContents = bytes
        defer { GalleryProtocol.fileContents = nil }
        var item = row(102)
        item["file_props"] = ["name":"Motion."+fileExtension,"size":bytes.count,"is_image":true]
        let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:item))
        model.openLibraryImage(post,context:[post])
        await model.imageViewerTask?.value
        let host = NSHostingView(rootView:NativeImageViewer(model:model))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:720,height:540),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil;window.close() }
        host.layoutSubtreeIfNeeded()
        func find(_ node:NSView) -> NativePlaybackImageView? {
            if let view = node as? NativePlaybackImageView, view.image === model.imageViewerImage { return view }
            return node.subviews.lazy.compactMap(find).first
        }
        let view = try XCTUnwrap(find(host))
        func isGreen() throws -> Bool {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds))
            view.cacheDisplay(in:view.bounds,to:bitmap)
            let swatch = try XCTUnwrap(bitmap.colorAt(x:bitmap.pixelsWide/2,y:bitmap.pixelsHigh/2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(max(swatch.greenComponent,swatch.blueComponent),0.4)
            return swatch.greenComponent > swatch.redComponent
        }
        func waitForGreen(_ expected:Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 1.7
            while try isGreen() != expected, ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds:20_000_000)
            }
            XCTAssertEqual(try isGreen(),expected)
        }
        let space = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:window.windowNumber,context:nil,characters:" ",charactersIgnoringModifiers:" ",isARepeat:false,keyCode:49))
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { XCTAssertTrue(host.performKeyEquivalent(with:space)) }
        try await waitForGreen(true)
        try await waitForGreen(false)
        let purpleStart = ProcessInfo.processInfo.systemUptime
        try await waitForGreen(true)
        XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime-purpleStart,0.52)
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        for _ in 0..<8 {
            try await Task.sleep(nanoseconds:100_000_000)
            XCTAssertTrue(try isGreen())
        }
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await waitForGreen(false)
        try await waitForGreen(true)
        try await waitForGreen(false)
        try await Task.sleep(nanoseconds:800_000_000)
        XCTAssertFalse(try isGreen())
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await waitForGreen(true)
        XCTAssertFalse(window.isVisible)
    }

    func testFilesGalleryArrowCanLeaveAnImageThatFailedToDecode() async throws {
        _ = NSApplication.shared
        let model = try await model()
        let previous = try post(100), broken = try post(101)
        var interruptRetry = false
        GalleryProtocol.attachment = { request, fields in
            if interruptRetry, fields["post_id"] == "101" {
                request.client?.urlProtocol(request, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let data = fields["post_id"] == "101" ? Data("Invalid image".utf8) : GalleryProtocol.png
            request.respond(data, mime: "image/png")
        }
        defer { GalleryProtocol.attachment = nil }
        model.openLibraryImage(broken, context: [previous, broken])
        await model.imageViewerTask?.value
        XCTAssertNil(model.imageViewerImage)
        XCTAssertEqual(model.imageViewerError, NativeLocalizedStrings.text("Could not display this image within the preview limits. Try again, or save the original file to open it."))

        let host = NSHostingView(rootView: NativeImageViewer(model: model).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 150_000_000)
        func previousButtonFrame() -> CGRect? {
            var pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityLabel?() == "Previous image" { return item.accessibilityFrame?() }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }
        let frame = try XCTUnwrap(previousButtonFrame())
        let point = window.convertPoint(fromScreen: CGPoint(x: frame.midX, y: frame.midY))
        try await window.clickGallery(at: point)
        for _ in 0..<100 where model.imageViewerPost?.id != previous.id {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, previous.id)
        XCTAssertNotNil(model.imageViewerImage)
        XCTAssertNil(model.imageViewerError)

        interruptRetry = true
        model.moveViewerImage(by: 1)
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, broken.id)
        XCTAssertEqual(model.imageViewerError, ChatAPIError.connection.errorDescription)
    }

    func testSpacePausesAndResumesAnimatedOriginalInTheFilesGallery() async throws {
        let model = try await model()
        _ = NSApplication.shared
        let fixture = try XCTUnwrap(Bundle.module.url(forResource:"GalleryPlayback",withExtension:"gif",subdirectory:"Fixtures"))
        let data = try Data(contentsOf:fixture)
        GalleryProtocol.fileContents = data
        defer { GalleryProtocol.fileContents = nil }
        var item = row(100)
        item["file_props"] = ["name":"fixture.gif","size":data.count,"is_image":true]
        let post = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:item))
        model.openLibraryImage(post,context:[post])
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerFrameCount,2)
        XCTAssertTrue(model.imageViewerOriginal)
        let image = try XCTUnwrap(model.imageViewerImage)
        let host = NSHostingView(rootView:NativeImageViewer(model:model))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:940,height:740),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil;window.close() }
        host.layoutSubtreeIfNeeded()
        func raster(in node:NSView, displaying image:NSImage) -> NSImageView? {
            if let view = node as? NSImageView,view.image === image { return view }
            return node.subviews.lazy.compactMap { raster(in:$0, displaying:image) }.first
        }
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
        let autoplay = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func checkPlayback(_ playing:Bool) async throws {
            let current = try XCTUnwrap(model.imageViewerImage)
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if raster(in:host, displaying:current)?.animates == playing { return }
                try await Task.sleep(nanoseconds:10_000_000)
            }
            XCTAssertEqual(raster(in:host, displaying:current)?.animates,playing)
        }
        try await checkPlayback(autoplay)
        let space = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:window.windowNumber,context:nil,characters:" ",charactersIgnoringModifiers:" ",isARepeat:false,keyCode:49))
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await checkPlayback(!autoplay)
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await checkPlayback(autoplay)
        XCTAssertTrue(model.imageViewerImage === image)
        XCTAssertEqual(model.imageViewerPost?.id,post.id)
        // A second opening of the same file can arrive before SwiftUI sees the first close.
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await checkPlayback(!autoplay)
        model.closeImageViewer()
        model.openLibraryImage(post,context:[post])
        await model.imageViewerTask?.value
        try await checkPlayback(autoplay)
        XCTAssertFalse(window.isVisible)
    }

    func testOversizedPanoramaKeepsABoundedPreviewAndNavigationRestoresOriginalLoading() async throws {
        let model = try await model()
        let panorama = try post(100), next = try post(101)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:32_769,pixelsHigh:16,
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        GalleryProtocol.png = try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
        model.openLibraryImage(panorama,context:[panorama,next])
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerQuality,.preview)
        XCTAssertEqual(model.imageViewerImage?.size.width,4096)
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerQuality,.limitedPreview)
        XCTAssertEqual(model.imageViewerImage?.size.width,4096)
        XCTAssertEqual(model.imageViewerFrameCount,1)
        XCTAssertNil(model.imageViewerError)
        model.viewOriginalImage()
        XCTAssertNil(model.imageViewerTask)

        let small = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:80,pixelsHigh:48,
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        GalleryProtocol.png = try XCTUnwrap(small.representation(using:.png,properties:[:]))
        model.moveViewerImage(by:1)
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerQuality,.preview)
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerQuality,.original)
        XCTAssertEqual(model.imageViewerImage?.size,NSSize(width:80,height:48))
    }

    func testFittedOriginalImageStaysInsideTheGalleryWhenResized() async throws {
        let model = try await model(), current = try post(100)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1600,pixelsHigh:1200,
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        GalleryProtocol.png = try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
        model.openLibraryImage(current,context:[current])
        await model.imageViewerTask?.value
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        let image = try XCTUnwrap(model.imageViewerImage)
        XCTAssertTrue(model.imageViewerOriginal)
        XCTAssertEqual(image.size,CGSize(width:1600,height:1200))
        let parent = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.alphaValue = 0
        parent.contentView = NSHostingView(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            NativeImageViewer(model: model)
        })
        parent.orderBack(nil)
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.orderOut(nil)
            parent.contentView = nil
            parent.close()
        }
        for _ in 0..<100 where parent.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        let window = try XCTUnwrap(parent.attachedSheet)
        window.alphaValue = 0
        let host = try XCTUnwrap(window.contentView)
        XCTAssertTrue(window.styleMask.contains(.resizable))
        if #available(macOS 15, *) {
            XCTAssertEqual(window.contentMinSize, CGSize(width: 640, height: 520))
            XCTAssertEqual(window.contentMaxSize, CGSize(width: 1000, height: 780))
        }
        func raster(in view:NSView) -> NSImageView? {
            if let raster = view as? NSImageView,raster.image === image { return raster }
            return view.subviews.lazy.compactMap { raster(in:$0) }.first
        }
        var widths:[CGFloat] = []
        for size in [CGSize(width:940,height:740),CGSize(width:680,height:530)] {
            window.setContentSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:40_000_000)
            let view = try XCTUnwrap(raster(in:host))
            let frame = view.convert(view.bounds,to:host)
            XCTAssertTrue(host.bounds.contains(frame),"Fitted image extends beyond the window: \(frame)")
            XCTAssertGreaterThan(frame.height,200)
            XCTAssertEqual(frame.width,frame.height * 4 / 3,accuracy:1.5)
            widths.append(frame.width)
        }
        XCTAssertLessThan(widths[1],widths[0])
        XCTAssertTrue(parent.attachedSheet === window)
        XCTAssertEqual(model.imageViewerPost?.id, current.id)

        let outside = NSPoint(x: 10, y: 10)
        XCTAssertFalse(window.frame.contains(parent.convertPoint(toScreen: outside)))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: outside, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: parent.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        NSApp.sendEvent(click)
        XCTAssertNil(model.imageViewerPost)
    }

    func testImageOnlyPageRejectsOtherChannelsThreadsNonimagesDeletedAndAmbiguousAnchors() throws {
        let valid = try [1,2,3].map { try post($0) }
        let result = try ChatImageHistoryPage(posts:valid.reversed(),channelID:93,anchorID:2,threadID:nil,direction:.around)
        XCTAssertEqual(result.posts.map(\.id),[1,2,3]);XCTAssertFalse(result.hasOlder);XCTAssertFalse(result.hasNewer)
        let invalid = [row(1,channel:94),row(1,thread:9),row(1,image:false),row(1,deleted:true)]
        for value in invalid {
            let bad = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:value))
            XCTAssertThrowsError(try ChatImageHistoryPage(posts:[bad,valid[1]],channelID:93,anchorID:2,threadID:nil,direction:.around))
        }
        for values in [[valid[0]],[valid[1],valid[1]]] {
            XCTAssertThrowsError(try ChatImageHistoryPage(posts:values,channelID:93,anchorID:2,threadID:nil,direction:.around))
        }
        XCTAssertThrowsError(try ChatImageHistoryPage(posts:valid,channelID:93,anchorID:2,threadID:nil,direction:.older))
    }
    func testTransportMatchesOfficialAnchoredImageFilterAndDirectionalCounts() async throws {
        let api = try await api();var requests:[[String:String]] = []
        GalleryProtocol.history = { request,fields in requests.append(fields);request.respond(self.page([self.row(100,thread:9)])) }
        for direction in [ChatImageHistoryDirection.around,.older,.newer] { _ = try await api.imageHistory(channelID:93,anchorID:100,threadID:9,direction:direction) }
        XCTAssertEqual(requests.map{$0["prev_count"]},["50","50","0"]);XCTAssertEqual(requests.map{$0["next_count"]},["50","0","50"])
        for request in requests {
            XCTAssertEqual(request["thread_id"],"9");XCTAssertEqual(request["post_id"],"100");XCTAssertEqual(request["version"],"5")
            XCTAssertEqual(try JSONDecoder().decode([String].self,from:Data(request["file_type"]!.utf8)),["image"])
        }
    }
    func testRemoteImagesExtendGalleryWithoutChangingTimelineOrSelectedImage() async throws {
        GalleryProtocol.history = { request,_ in request.respond(self.page([self.row(1),self.row(50),self.row(100)])) }
        let model = try await model(),current = try post(100);model.posts = [current]
        model.openImage(current);await model.imageHistoryTask?.value;await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerCount,3);XCTAssertEqual(model.imageViewerPost?.id,100);XCTAssertEqual(model.posts.map(\.id),[100])
        XCTAssertEqual(model.imageViewerPosition,3);XCTAssertTrue(model.canViewPreviousImage);XCTAssertFalse(model.canViewNextImage)
        model.moveViewerImage(by:-1);await model.imageViewerTask?.value;XCTAssertEqual(model.imageViewerPost?.id,50)
    }
    func testDeletingAdjacentImageDuringHistoryReadKeepsOriginalAndSkipsDeletedImage() async throws {
        let model = try await model()
        let images = try [10, 20, 30].map { try post($0) }
        model.posts = images
        let started = expectation(description: "Gallery history requested")
        var held: GalleryProtocol?
        GalleryProtocol.history = { request, _ in held = request; started.fulfill() }
        model.openImage(images[1])
        await fulfillment(of: [started], timeout: 2)
        let history = model.imageHistoryTask
        await model.imageViewerTask?.value
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        let original = try XCTUnwrap(model.imageViewerImage)
        XCTAssertTrue(model.imageViewerOriginal)

        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(93), "post_id": .integer(10)])))
        XCTAssertEqual(model.imageViewerPost?.id, 20)
        XCTAssertEqual(model.imageViewerCount, 2)
        XCTAssertEqual(model.imageViewerPosition, 1)
        held?.respond(page([row(10), row(20), row(30)]))
        await history?.value
        XCTAssertTrue(model.imageViewerImage === original)
        XCTAssertTrue(model.imageViewerOriginal)
        XCTAssertEqual(model.imageViewerCount, 2)
        XCTAssertFalse(model.canViewPreviousImage)
        model.moveViewerImage(by: 1)
        XCTAssertEqual(model.imageViewerPost?.id, 30)
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(93), "post_id": .integer(30)])))
        XCTAssertNil(model.imageViewerPost)
        XCTAssertNil(model.imageViewerImage)
        XCTAssertEqual(model.imageViewerCount, 0)
    }

    func testRefreshOfCollectionReplyAttachmentChecksTheParentBeforeTrustingTheReply() async throws {
        for document in [false,true] {
            for softDeleted in [false,true] {
                let model = try await model()
                let rootID = 70, replyID = 80
                var root = row(rootID), file = row(replyID,thread:rootID)
                if document { file["file_props"] = ["name":"collection.txt","is_image":false,"size":5] }
                let reply = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:file))
                var parentReads = 0, replyReads = 0, offline = true, available = true
                GalleryProtocol.history = { request, fields in
                    switch fields["post_id"] {
                    case "70":
                        parentReads += 1
                        if offline { request.client?.urlProtocol(request,didFailWithError:URLError(.networkConnectionLost));return }
                        request.respond(self.page(available || softDeleted ? [root] : []))
                    case "80":
                        replyReads += 1
                        request.respond(self.page([file]))
                    default: request.respond(self.page([]))
                    }
                }
                if document { GalleryProtocol.fileContents = Data("Hello".utf8) }
                defer { GalleryProtocol.fileContents = nil }
                model.draft = "Unsent in Files"; model.threadDrafts[70] = "Unsent reply"
                if document { model.openDocumentPreview(reply); await model.documentPreviewTask?.value }
                else { model.openLibraryImage(reply,context:[reply]);await model.imageViewerTask?.value }
                let decoded = model.imageViewerImage
                model.refreshMessages();await model.historyTask?.value
                XCTAssertEqual(parentReads,1)
                XCTAssertEqual(replyReads,0)
                XCTAssertNotNil(model.error)
                XCTAssertEqual((model.documentPreviewPost ?? model.imageViewerPost)?.id,80)
                XCTAssertFalse(model.deletedPostIDs.contains(70))
                offline = false
                model.refreshMessages();await model.historyTask?.value
                XCTAssertEqual(replyReads,1)
                XCTAssertNil(model.error)
                if document { guard case .text(let text) = model.documentPreviewContent else { return XCTFail("Lost document") };XCTAssertEqual(text,"Hello") }
                else { XCTAssertNotNil(decoded);XCTAssertTrue(model.imageViewerImage === decoded) }
                available = false
                if softDeleted { root["delete_at"] = 123 }
                model.refreshMessages();await model.historyTask?.value
                XCTAssertEqual(parentReads,3)
                XCTAssertEqual(replyReads,1)
                XCTAssertNil(model.imageViewerPost)
                XCTAssertNil(model.documentPreviewPost)
                XCTAssertFalse(model.canReadSearchResult(reply))
                XCTAssertEqual(model.draft,"Unsent in Files")
                XCTAssertEqual(model.threadDrafts[70],"Unsent reply")
                model.signOutLocally()
            }
        }
    }

    func testMalformedOrDeniedParentLookupDoesNotRecordAThreadDeletion() async throws {
        let model = try await model(), reply = try post(80,thread:70)
        var denied = false
        GalleryProtocol.history = { request, fields in
            if fields["post_id"] == "70" {
                if denied { request.respond(Data(#"{"success":false,"error":{"code":105}}"#.utf8)) }
                else { request.respond(self.page([self.row(71)])) }
            } else { request.respond(self.page([])) }
        }
        model.openLibraryImage(reply,context:[reply]);await model.imageViewerTask?.value
        let original = try XCTUnwrap(model.imageViewerImage)
        model.refreshMessages();await model.historyTask?.value
        XCTAssertTrue(model.imageViewerImage === original)
        XCTAssertNotNil(model.error)
        denied = true
        model.refreshMessages();await model.historyTask?.value
        XCTAssertNil(model.imageViewerPost)
        XCTAssertFalse(model.deletedPostIDs.contains(70))
    }

    func testLateMissingParentCannotCloseReplacementOrOverrideANewerLiveRoot() async throws {
        for replacement in [false,true] {
            let model = try await model(), reply = try post(80,thread:70), other = try post(81,thread:71)
            let started = expectation(description:"Parent lookup")
            var held: GalleryProtocol?
            GalleryProtocol.history = { request, fields in
                if fields["post_id"] == "70" && held == nil { held = request;started.fulfill() }
                else if let id = Int(fields["post_id"] ?? "") {
                    request.respond(self.page([self.row(id,thread:id == 80 ? 70 : 0)]))
                } else { request.respond(self.page([])) }
            }
            model.openLibraryImage(reply,context:[reply,other]);await model.imageViewerTask?.value
            model.refreshMessages();await fulfillment(of:[started],timeout:2)
            if replacement { model.moveViewerImage(by:1);await model.imageViewerTask?.value }
            else { await deliverImageEvent("client.post.set",id:70,to:model) }
            held?.respond(page([]));await model.historyTask?.value
            XCTAssertEqual(model.imageViewerPost?.id,replacement ? 81 : 80)
            XCTAssertFalse(model.deletedPostIDs.contains(70))
            XCTAssertNil(model.error)
            model.signOutLocally()
        }
    }

    func testOffscreenConversationRootUpdateRetiresADeletedSearchReplySource() async throws {
        let model = try await model(), reply = try searchPost(80,channel:94,thread:70)
        model.channels.append(try searchChannel(94))
        GalleryProtocol.history = { request,_ in request.respond(self.page([self.row(70,channel:94,deleted:true)])) }
        model.openSearchImage(reply,context:[reply],owner:UUID())
        await model.imageViewerTask?.value
        model.handleLiveEvent(.init(name:"client.post.update",payload:.object(["channel_id":.integer(94),"post_id":.integer(70)])))
        for task in Array(model.eventTasks.values) { await task.value }
        XCTAssertNil(model.imageViewerPost)
        XCTAssertFalse(model.canReadSearchResult(reply))
        XCTAssertEqual(model.selection,93)
    }

    func testDeletedThreadRetiresItsCollectionPreviewAndRejectsAStaleResult() async throws {
        for document in [false,true] {
            let model = try await model(), owner = UUID()
            model.channels.append(try searchChannel(94))
            var fields = row(80,channel:94,thread:70)
            if document { fields["file_props"] = ["name":"collection.txt","size":5,"is_image":false] }
            let reply = try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:fields))
            func open() {
                if document { model.openSearchDocument(reply,owner:owner) }
                else { model.openSearchImage(reply,context:[reply],owner:owner) }
            }
            model.draft = "Unsent in original conversation"
            model.threadDrafts[70] = "Unsent in thread"
            open()
            XCTAssertEqual((model.documentPreviewPost ?? model.imageViewerPost)?.id,80)
            model.handleLiveEvent(.init(name:"client.post.delete",payload:.object(["channel_id":.integer(94),"post_id":.integer(70)])))
            XCTAssertNil(model.documentPreviewPost)
            XCTAssertNil(model.imageViewerPost)
            XCTAssertFalse(model.canReadSearchResult(reply))
            open()
            XCTAssertNil(model.documentPreviewPost)
            XCTAssertNil(model.imageViewerPost)
            XCTAssertFalse(document ? model.jumpFromDocumentPreview() : model.jumpFromImageViewer())
            XCTAssertEqual(model.selection,93)
            XCTAssertEqual(model.draft,"Unsent in original conversation")
            XCTAssertEqual(model.threadDrafts[70],"Unsent in thread")
            model.signOutLocally()
        }
    }

    func testGalleryPagesOverAttachmentsFromDeletedThreadWhileKeepingTheCurrentOriginal() async throws {
        for search in [false,true] {
            let model = try await model(), current = try post(20,thread:12), removed = try post(30,thread:13)
            let another = try post(31,thread:13), surviving = try post(32,thread:14)
            var reads = 0
            let loader: () async throws -> ChatLibraryImagePage = {
                reads += 1
                let more = reads == 1
                return .init(posts:more ? [current,removed,another] : [current,removed,another,surviving],hasMore:more,cursor:more ? 3 : 4)
            }
            if search { model.openSearchImage(current,context:[current,removed],owner:UUID(),hasMore:true,loadMore:loader) }
            else { model.openLibraryImage(current,context:[current,removed],hasMore:true,loadMore:loader) }
            await model.imageViewerTask?.value
            model.viewOriginalImage()
            await model.imageViewerTask?.value
            let original = try XCTUnwrap(model.imageViewerImage)
            await deliverImageEvent("client.post.delete",id:13,to:model)
            XCTAssertEqual(model.imageViewerCount,1)
            XCTAssertTrue(model.imageViewerImage === original)
            model.moveViewerImage(by:1)
            await model.imageHistoryTask?.value
            XCTAssertEqual(reads,2)
            XCTAssertEqual(model.imageViewerPost?.id,32)
            XCTAssertEqual(model.imageViewerCount,2)
            XCTAssertFalse(model.canViewNextImage)
            model.signOutLocally()
        }
    }

    func testCollectionReceivesDeletionAfterAdjacentImageLeavesOwnedGallery() async throws {
        let model = try await model()
        let owner = UUID(), current = try post(10), adjacent = try searchPost(20, channel: 94)
        model.channels.append(try searchChannel(94))
        model.openSearchImage(current, context: [current, adjacent], owner: owner)
        let subscription = model.collectionChanges.sink { change in
            model.closeCollectionPreviews(owner: owner, changed: change)
        }
        defer { subscription.cancel() }
        model.handleLiveEvent(.init(name: "client.post.delete", payload: .object(["channel_id": .integer(94), "post_id": .integer(20)])))
        XCTAssertEqual(model.searchImageOwner, owner)
        XCTAssertEqual(model.imageViewerPost?.id, current.id)
        XCTAssertEqual(model.imageViewerCount, 1)
        XCTAssertFalse(model.canViewNextImage)
    }

    func testLiveCaptionEditKeepsOriginalAndSurvivesLateGalleryPageAndNavigation() async throws {
        let model = try await model(), current = try post(10), next = try post(20)
        model.posts = [current, next]
        let started = expectation(description: "Image history is in flight")
        var held: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil {
                held = request
                started.fulfill()
            } else {
                let id = Int(fields["post_id"]!)!
                var edited = self.row(id)
                edited["message"] = "New caption \(id)"
                request.respond(self.page([edited]))
            }
        }
        model.openImage(current)
        await fulfillment(of: [started], timeout: 2)
        let history = model.imageHistoryTask
        await model.imageViewerTask?.value
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        let original = try XCTUnwrap(model.imageViewerImage)
        for id in [current.id, next.id] {
            model.handleLiveEvent(.init(name: "client.post.update", payload: .object(["channel_id": .integer(93), "post_id": .integer(id)])))
            for task in Array(model.eventTasks.values) { await task.value }
        }
        XCTAssertEqual(model.posts.first?.message, "New caption 10")
        XCTAssertEqual(model.imageViewerPost?.message, "New caption 10")
        XCTAssertTrue(model.imageViewerImage === original)
        XCTAssertTrue(model.imageViewerOriginal)
        held?.respond(page([row(10), row(20)]))
        await history?.value
        model.moveViewerImage(by: 1)
        XCTAssertEqual(model.imageViewerPost?.message, "New caption 20")
        model.moveViewerImage(by: -1)
        XCTAssertEqual(model.imageViewerPost?.message, "New caption 10")
    }

    func testOffscreenDownloadReceiptKeepsCaptionEditsAndRetiresAReplacedFileID() async throws {
        let model = try await model()
        model.channels.append(try searchChannel(94))
        var fields = row(20, channel: 94)
        func file(_ id: Int) -> [String: Any] {
            ["id": id, "name": "synthetic.png", "size": 10, "is_image": true]
        }
        fields["file_props"] = file(100)
        let original = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        await model.saveAttachment(original, chooseDestination: { _ in nil })
        let receipt = try XCTUnwrap(model.downloadHistory.first)
        let event = ChatLiveEvent(name: "client.post.update", payload: .object(["channel_id": .integer(94), "post_id": .integer(20)]))
        fields["message"] = "Revised caption"
        fields["update_at"] = 100
        GalleryProtocol.history = { request, _ in request.respond(self.page([fields])) }
        model.handleLiveEvent(event)
        for task in Array(model.eventTasks.values) { await task.value }
        XCTAssertTrue(model.canRetryDownload(receipt))
        fields["file_props"] = file(101)
        fields["update_at"] = 101
        model.handleLiveEvent(event)
        for task in Array(model.eventTasks.values) { await task.value }
        XCTAssertTrue(receipt.sourceRemoved)
        XCTAssertFalse(model.canRetryDownload(receipt))
        XCTAssertEqual(model.selection, 93)
        XCTAssertTrue(model.posts.isEmpty)
        let updated = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        await model.saveAttachment(updated, chooseDestination: { _ in nil })
        XCTAssertEqual(model.downloadHistory.count, 2)
        XCTAssertTrue(model.canRetryDownload(try XCTUnwrap(model.downloadHistory.first)))
    }

    func testCrossChannelSearchImageReceivesCaptionAndClosesWhenAttachmentChanges() async throws {
        let model = try await model(), current = try searchPost(20, channel: 94)
        model.channels.append(try searchChannel(94))
        model.openSearchImage(current, context: [current], owner: UUID())
        await model.imageViewerTask?.value
        let original = try XCTUnwrap(model.imageViewerImage)
        var response = row(20, channel: 94)
        response["message"] = "New search caption"
        GalleryProtocol.history = { request, _ in request.respond(self.page([response])) }
        let event = ChatLiveEvent(name: "client.post.update", payload: .object(["channel_id": .integer(94), "post_id": .integer(20)]))
        model.handleLiveEvent(event)
        for task in Array(model.eventTasks.values) { await task.value }
        XCTAssertEqual(model.imageViewerPost?.message, "New search caption")
        XCTAssertTrue(model.imageViewerImage === original)
        response["file_props"] = ["name": "replacement.png", "is_image": true, "size": 20]
        model.handleLiveEvent(event)
        for task in Array(model.eventTasks.values) { await task.value }
        XCTAssertNil(model.imageViewerPost)
        XCTAssertNil(model.imageViewerImage)
        XCTAssertNil(model.searchImageOwner)
        XCTAssertEqual(model.selection, 93)
    }

    func testOverlappingFilePageUpdatesOpenImageWithoutALiveEvent() async throws {
        func image(_ revision: Int, filename: String) throws -> ChatPost {
            var fields = row(10)
            fields["update_at"] = revision
            fields["message"] = "Caption \(revision)"
            fields["file_props"] = ["name": filename, "is_image": true, "size": 10]
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let first = try image(1, filename: "synthetic.png")
        for filename in ["synthetic.png", "replacement.png"] {
            let revised = try image(2, filename: filename)
            let library = NativeConversationLibraryStore()
            library.load(kind: .files, query: "", channelID: 93) { _, offset, _ in
                .init(search_results: [offset == 0 ? first : revised], total: 2)
            }
            await library.task?.value
            let model = try await model()
            model.openLibraryImage(first, context: library.posts, hasMore: library.hasMore, loadMore: library.imageGalleryLoader())
            await model.imageViewerTask?.value
            let raster = try XCTUnwrap(model.imageViewerImage)
            model.moveViewerImage(by: 1)
            await model.imageHistoryTask?.value
            XCTAssertEqual(library.posts.first?.message, "Caption 2")
            if filename == "synthetic.png" {
                XCTAssertEqual(model.imageViewerPost?.message, "Caption 2")
                XCTAssertTrue(model.imageViewerImage === raster)
            } else {
                XCTAssertNil(model.imageViewerPost)
                XCTAssertNil(model.imageViewerImage)
            }
            model.signOutLocally()
        }
    }

    func testFilesPageUsesNewestKnownCaptionAndHonoursRemovedImage() async throws {
        let current = try post(10), next = try post(20)
        for (revision, isImage) in [(1, true), (3, true), (1, false)] {
            let model = try await model()
            var updated = row(10)
            updated["update_at"] = 2
            updated["message"] = "Live caption"
            GalleryProtocol.history = { request, _ in request.respond(self.page([updated])) }
            var pageRow = row(10, image: isImage)
            pageRow["update_at"] = revision
            pageRow["message"] = "Page caption"
            let pagedSource = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: pageRow))
            model.openLibraryImage(current, context: [current], hasMore: true) {
                .init(posts: [pagedSource, next], hasMore: false, cursor: 2)
            }
            model.handleLiveEvent(.init(name: "client.post.update", payload: .object(["channel_id": .integer(93), "post_id": .integer(10)])))
            for task in Array(model.eventTasks.values) { await task.value }
            XCTAssertEqual(model.imageViewerPost?.message, "Live caption")
            model.moveViewerImage(by: 1)
            await model.imageHistoryTask?.value
            if isImage {
                XCTAssertEqual(model.imageViewerPost?.id, next.id)
                model.moveViewerImage(by: -1)
                XCTAssertEqual(model.imageViewerPost?.message, revision == 3 ? "Page caption" : "Live caption")
            } else {
                XCTAssertNil(model.imageViewerPost)
            }
            model.signOutLocally()
        }
    }

    func testBothGalleryEdgesFetchAnotherPageAndAdvanceExactlyOneImage() async throws {
        for older in [true,false] {
            var anchors:[Int] = []
            GalleryProtocol.history = { request,fields in
                let anchor = Int(fields["post_id"]!)!;anchors.append(anchor)
                let ids = anchors.count == 1 ? (older ? Array(51...101) : Array(1...51)) : (older ? Array(2...51) : Array(51...100))
                request.respond(self.page(ids.map { self.row($0) }))
            }
            let model = try await model(),current = try post(older ? 101 : 1);model.posts = [current]
            model.openImage(current);await model.imageHistoryTask?.value
            for _ in 0..<50 { model.moveViewerImage(by:older ? -1 : 1) }
            XCTAssertEqual(model.imageViewerPost?.id,51)
            model.moveViewerImage(by:older ? -1 : 1);await model.imageHistoryTask?.value
            XCTAssertEqual(anchors,[older ? 101 : 1,51]);XCTAssertEqual(model.imageViewerPost?.id,older ? 50 : 52)
            XCTAssertEqual(model.imageViewerCount,100);XCTAssertEqual(model.posts.map(\.id),[current.id])
            model.closeImageViewer()
        }
    }

    func testReachingEitherEdgePrefetchesWithoutMovingAndRetryPreservesTheSelection() async throws {
        for step in [-1, 1] {
            let model = try await model()
            model.posts = [try post(101)]
            let centered = Array(51...151)
            let boundary = 101 + 50 * step
            let neighbor = boundary + step
            var requests = 0
            GalleryProtocol.history = { request, fields in
                requests += 1
                if requests == 1 {
                    request.respond(self.page(centered.map { self.row($0) }))
                    return
                }
                XCTAssertEqual(fields["post_id"], String(boundary))
                XCTAssertEqual(fields["prev_count"], step < 0 ? "50" : "0")
                XCTAssertEqual(fields["next_count"], step > 0 ? "50" : "0")
                if requests == 2 { request.respond(Data(#"{"success":false,"error":{"code":500}}"#.utf8)) }
                else { request.respond(self.page([self.row(boundary), self.row(neighbor)])) }
            }
            model.openImage(model.posts[0])
            await model.imageHistoryTask?.value
            for _ in 0..<50 { model.moveViewerImage(by: step) }
            await model.imageHistoryTask?.value
            XCTAssertEqual(requests, 2)
            XCTAssertEqual(model.imageViewerPost?.id, Int64(boundary))
            XCTAssertNotNil(model.imageHistoryError)
            model.retryImageHistory()
            await model.imageHistoryTask?.value
            XCTAssertEqual(requests, 3)
            XCTAssertNil(model.imageHistoryError)
            XCTAssertEqual(model.imageViewerPost?.id, Int64(boundary))
            model.moveViewerImage(by: step)
            XCTAssertEqual(model.imageViewerPost?.id, Int64(neighbor))
            XCTAssertEqual(model.posts.map(\.id), [101])
        }
    }

    func testReachingOppositeEdgeSupersedesAnUnfinishedPrefetch() async throws {
        let model = try await model()
        model.posts = [try post(101)]
        let fetchingOlder = expectation(description: "Older edge requested")
        var olderRequest: GalleryProtocol?
        var anchors: [String] = []
        GalleryProtocol.history = { request, fields in
            let anchor = fields["post_id"]!
            anchors.append(anchor)
            switch anchor {
            case "101": request.respond(self.page((51...151).map { self.row($0) }))
            case "51": olderRequest = request; fetchingOlder.fulfill()
            case "151": request.respond(self.page([self.row(151), self.row(152)]))
            default: XCTFail("Unexpected image anchor \(anchor)")
            }
        }
        model.openImage(model.posts[0])
        await model.imageHistoryTask?.value
        for _ in 0..<50 { model.moveViewerImage(by: -1) }
        await fulfillment(of: [fetchingOlder], timeout: 2)
        let olderTask = model.imageHistoryTask
        for _ in 0..<100 { model.moveViewerImage(by: 1) }
        XCTAssertEqual(model.imageViewerPost?.id, 151)
        model.moveViewerImage(by: 1)
        if olderTask?.isCancelled == false { olderRequest?.respond(page([row(51)])) }
        await model.imageHistoryTask?.value
        XCTAssertEqual(anchors, ["101", "51", "151"])
        XCTAssertEqual(model.imageViewerPost?.id, 152)
        XCTAssertNil(model.imageHistoryError)
        XCTAssertTrue(model.canViewPreviousImage)
        XCTAssertFalse(model.canViewNextImage)
    }
    func testAlreadyLoadedImageCanOpenDuringDiscoveryAndAnOutlyingSelectionGetsItsOwnPage() async throws {
        let model = try await model(), first = try post(100), distant = try post(250)
        model.posts = [first, distant]
        model.draft = "Unsent gallery draft"
        let started = expectation(description: "First gallery page held")
        var held: GalleryProtocol?
        var anchors: [String] = []
        GalleryProtocol.history = { request, fields in
            anchors.append(fields["post_id"] ?? "")
            if fields["post_id"] == "100" { held = request; started.fulfill() }
            else { request.respond(self.page([self.row(249), self.row(250), self.row(251)])) }
        }
        model.openImage(first)
        await fulfillment(of: [started], timeout: 2)
        let discovery = model.imageHistoryTask
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeImageViewer(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 650),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        let rightArrow = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{f703}",
            charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124))
        XCTAssertTrue(host.performKeyEquivalent(with: rightArrow))
        await Task.yield()
        XCTAssertEqual(model.imageViewerPost?.id, 250)
        held?.respond(page((100...150).map { row($0) }))
        await discovery?.value
        await model.imageHistoryTask?.value
        XCTAssertEqual(anchors, ["100", "250"])
        XCTAssertEqual(model.imageViewerCount, 3)
        XCTAssertTrue(model.imageGalleryContainsSource(postID: 249, channelID: 93))
        XCTAssertTrue(model.imageGalleryContainsSource(postID: 251, channelID: 93))
        XCTAssertEqual(model.imageViewerPosition, 2)
        XCTAssertEqual(model.draft, "Unsent gallery draft")
    }

    func testRetryOfFailedEdgeAdvancesOneImageAndLoadedNavigationSupersedesPendingEdge() async throws {
        for step in [-1, 1] {
            let model = try await model()
            let start = step == -1 ? 201 : 101
            model.posts = [try post(start)]
            let ids = step == -1 ? Array(151...201) : Array(101...151)
            let nextPage = step == -1 ? Array(101...151) : Array(151...201)
            GalleryProtocol.history = { request, _ in request.respond(self.page(ids.map { self.row($0) })) }
            model.openImage(model.posts[0])
            await model.imageHistoryTask?.value
            for _ in 0..<50 { model.moveViewerImage(by: step) }
            GalleryProtocol.history = { request, _ in request.respond(Data(#"{"success":false,"error":{"code":500}}"#.utf8)) }
            model.moveViewerImage(by: step)
            await model.imageHistoryTask?.value
            XCTAssertNotNil(model.imageHistoryError)
            GalleryProtocol.history = { request, _ in request.respond(self.page(nextPage.map { self.row($0) })) }
            model.retryImageHistory()
            await model.imageHistoryTask?.value
            XCTAssertEqual(model.imageViewerPost?.id, Int64(151 + step))
            guard model.imageViewerPost?.id == Int64(151 + step) else { continue }
            for _ in 0..<49 { model.moveViewerImage(by: step) }
            let edge = try XCTUnwrap(model.imageViewerPost?.id)
            let started = expectation(description: "Directional page held")
            var held: GalleryProtocol?
            GalleryProtocol.history = { request, _ in held = request; started.fulfill() }
            model.moveViewerImage(by: step)
            await fulfillment(of: [started], timeout: 2)
            let pending = model.imageHistoryTask
            XCTAssertFalse(step < 0 ? model.canViewPreviousImage : model.canViewNextImage)
            model.moveViewerImage(by: -step)
            XCTAssertEqual(model.imageViewerPost?.id, edge - Int64(step))
            model.moveViewerImage(by: step)
            XCTAssertEqual(model.imageViewerPost?.id, edge)
            // Return to the same boundary deliberately. Only a fresh arrow
            // press may advance past it when the held page finishes.
            let nextID = Int(edge) + step
            held?.respond(page([row(Int(edge)), row(nextID)]))
            await pending?.value
            XCTAssertEqual(model.imageViewerPost?.id, edge)
            XCTAssertFalse(model.imageHistoryLoading)
        }
    }
    func testFailedMetadataReadKeepsCurrentImageAndRetryLoadsHistory() async throws {
        GalleryProtocol.history = { request,_ in request.respond(Data(#"{"success":false,"error":{"code":500}}"#.utf8)) }
        let model = try await model(),current = try post(2);model.posts = [current]
        model.openImage(current);await model.imageHistoryTask?.value;await model.imageViewerTask?.value
        XCTAssertNotNil(model.imageHistoryError);XCTAssertNil(model.imageViewerError);XCTAssertNotNil(model.imageViewerImage);XCTAssertEqual(model.imageViewerPost?.id,2)
        GalleryProtocol.history = { request,_ in request.respond(self.page([self.row(1),self.row(2)])) }
        model.retryImageHistory();await model.imageHistoryTask?.value
        XCTAssertNil(model.imageHistoryError);XCTAssertEqual(model.imageViewerCount,2)
    }
    func testCloseAndReopenCannotReceiveHeldPreviousGalleryResponse() async throws {
        var held:GalleryProtocol?;let started = expectation(description:"History request held")
        GalleryProtocol.history = { request,_ in held = request;started.fulfill() }
        let model = try await model(),first = try post(2),second = try post(100);model.posts = [first,second]
        model.openImage(first);await fulfillment(of:[started],timeout:1);let old = model.imageHistoryTask
        model.closeImageViewer();GalleryProtocol.history = { request,_ in request.respond(self.page([self.row(100),self.row(101)])) }
        model.openImage(second);await model.imageHistoryTask?.value
        held?.respond(page([row(1),row(2)]));await old?.value
        XCTAssertEqual(model.imageViewerPost?.id,100);XCTAssertEqual(model.imageViewerCount,2);XCTAssertFalse(model.canViewPreviousImage)
    }
    func testLibraryGallerySkipsMultipleNonimagePagesUsingRawOffsets() async throws {
        let library = NativeConversationLibraryStore();var offsets:[Int] = []
        let rows = try (1...100).reversed().map { id in try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row(id,image:id == 100 || id == 1))) }
        library.load(kind:.files,query:"synthetic",channelID:93,accountGeneration:7) { query,offset,_ in
            XCTAssertEqual(query,"synthetic");offsets.append(offset);return .init(search_results:Array(rows.dropFirst(offset).prefix(25)),total:rows.count)
        };await library.task?.value
        let model = try await model();model.posts = [try post(999)]
        model.openLibraryImage(rows[0],context:library.posts,hasMore:library.hasMore,loadMore:library.imageGalleryLoader())
        XCTAssertEqual(model.imageViewerCount,1);XCTAssertTrue(model.canViewNextImage)
        model.moveViewerImage(by:1);await model.imageHistoryTask?.value
        XCTAssertEqual(offsets,[0,25,50,75]);XCTAssertEqual(library.posts.count,100)
        XCTAssertEqual(model.imageViewerPost?.id,1);XCTAssertEqual(model.imageViewerCount,2);XCTAssertFalse(model.canViewNextImage)
        XCTAssertEqual(model.posts.map(\.id),[999])
    }
    func testLibraryPageFailureCanRetryWithoutSkippingRawRowsOrLosingCurrentImage() async throws {
        let library = NativeConversationLibraryStore();var offsets:[Int] = [];var fail = true
        let rows = try (1...31).reversed().map { id in try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row(id,image:id == 31 || id == 1))) }
        library.load(kind:.files,query:"",channelID:93,accountGeneration:7) { _,offset,_ in
            offsets.append(offset);if offset == 25 && fail { throw URLError(.networkConnectionLost) }
            return .init(search_results:Array(rows.dropFirst(offset).prefix(25)),total:rows.count)
        };await library.task?.value
        let model = try await model();model.openLibraryImage(rows[0],context:library.posts,hasMore:library.hasMore,loadMore:library.imageGalleryLoader())
        model.moveViewerImage(by:1);await model.imageHistoryTask?.value;await model.imageViewerTask?.value
        XCTAssertNotNil(model.imageHistoryError);XCTAssertEqual(model.imageViewerPost?.id,31);XCTAssertNotNil(model.imageViewerImage)
        fail = false;model.retryImageHistory();await model.imageHistoryTask?.value
        XCTAssertEqual(offsets,[0,25,0,25]);XCTAssertNil(model.imageHistoryError);XCTAssertEqual(model.imageViewerPost?.id,1);XCTAssertEqual(library.posts.count,31)
    }
    func testLibraryGalleryKeepsResultOrderAndRejectsLateClosedViewerPage() async throws {
        let model = try await model(),first = try post(10),second = try post(20),next = try post(5)
        var resume:CheckedContinuation<ChatLibraryImagePage,Never>?;let entered = expectation(description:"Library continuation held")
        model.openLibraryImage(second,context:[first,second],hasMore:true) {
            entered.fulfill();return await withCheckedContinuation { resume = $0 }
        }
        model.moveViewerImage(by:1);await fulfillment(of:[entered],timeout:1);let old = model.imageHistoryTask
        model.closeImageViewer();model.openLibraryImage(first,context:[first,next])
        resume?.resume(returning:.init(posts:[first,second,next],hasMore:false,cursor:50));await old?.value
        XCTAssertEqual(model.imageViewerPost?.id,10);XCTAssertEqual(model.imageViewerCount,2)
        model.moveViewerImage(by:1);XCTAssertEqual(model.imageViewerPost?.id,5,"Library order must not be replaced by timeline ID ordering")
    }
    func testBackingUpInLibraryWhileLoadingKeepsNewSelectionWhenPageArrives() async throws {
        let model = try await model()
        let first = try post(30), second = try post(20), third = try post(10)
        let started = expectation(description: "Library page held")
        var resume: CheckedContinuation<ChatLibraryImagePage, Never>?
        var reads = 0
        model.openLibraryImage(second, context: [first, second], hasMore: true) {
            reads += 1
            if reads == 1 {
                started.fulfill()
                return await withCheckedContinuation { resume = $0 }
            }
            return .init(posts: [first, second, third], hasMore: false, cursor: 3)
        }
        model.moveViewerImage(by: 1)
        await fulfillment(of: [started], timeout: 2)
        let pending = model.imageHistoryTask
        XCTAssertTrue(model.canViewPreviousImage)
        XCTAssertFalse(model.canViewNextImage)
        model.moveViewerImage(by: -1)
        XCTAssertEqual(model.imageViewerPost?.id, 30)
        resume?.resume(returning: .init(posts: [first, second, third], hasMore: false, cursor: 3))
        await pending?.value
        XCTAssertEqual(model.imageViewerPost?.id, 30)
        model.moveViewerImage(by: 1)
        XCTAssertEqual(model.imageViewerPost?.id, 20)
        model.moveViewerImage(by: 1)
        await model.imageHistoryTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, 10)
        XCTAssertFalse(model.canViewNextImage)
        XCTAssertEqual(reads, 1)
    }
    func testReturningToFilesOrSearchEdgeCanRequestNextAgainDuringTheSamePageRead() async throws {
        let first = try post(30), edge = try post(20), next = try post(10)
        for fromSearch in [false, true] {
            let model = try await model()
            let started = expectation(description: "First page read")
            var continuation: CheckedContinuation<ChatLibraryImagePage, Never>?
            var reads = 0
            let load: () async throws -> ChatLibraryImagePage = {
                reads += 1
                if reads == 1 {
                    started.fulfill()
                    return await withCheckedContinuation { continuation = $0 }
                }
                return .init(posts: [first, edge, next], hasMore: false, cursor: 4)
            }
            if fromSearch {
                model.openSearchImage(edge, context: [first, edge], owner: UUID(), hasMore: true, loadMore: load)
            } else {
                model.openLibraryImage(edge, context: [first, edge], hasMore: true, loadMore: load)
            }
            model.moveViewerImage(by: 1)
            await fulfillment(of: [started], timeout: 2)
            let pending = model.imageHistoryTask
            model.moveViewerImage(by: -1)
            model.moveViewerImage(by: 1)
            XCTAssertEqual(model.imageViewerPost?.id, edge.id)
            XCTAssertTrue(model.canViewNextImage)
            model.moveViewerImage(by: 1)
            XCTAssertFalse(model.canViewNextImage)
            XCTAssertEqual(reads, 1)
            // The pending page contains only a non-image. The renewed Next
            // must continue reading until it finds exactly one adjacent image.
            continuation?.resume(returning: .init(posts: [first, edge], hasMore: true, cursor: 3))
            await pending?.value
            XCTAssertEqual(model.imageViewerPost?.id, next.id)
            XCTAssertEqual(reads, 2)
            XCTAssertFalse(model.canViewNextImage)
        }
    }

    func testLibraryGalleryStopsWhenCurrentSourceDisappearsOrCursorDoesNotAdvance() async throws {
        let model = try await model(),current = try post(10)
        model.openLibraryImage(current,context:[current],hasMore:true) { .init(posts:[],hasMore:false,cursor:25) }
        model.moveViewerImage(by:1);await model.imageHistoryTask?.value;XCTAssertNil(model.imageViewerPost)
        var reads = 0
        model.openLibraryImage(current,context:[current],hasMore:true) { reads += 1;return .init(posts:[current],hasMore:true,cursor:25) }
        model.moveViewerImage(by:1);await model.imageHistoryTask?.value
        XCTAssertEqual(reads,2);XCTAssertNotNil(model.imageHistoryError);XCTAssertEqual(model.imageViewerPost?.id,10)
    }
    func testGalleryJumpKeepsThreadPresentedUntilTheRequestedReplyPageArrives() async throws {
        let model = try await model()
        let root = try post(10), original = try post(12, thread: 10)
        model.posts = [root]
        await exerciseThreadJump(model, root: root, original: original, dismissDuringRead: false)
    }

    func testDismissingThreadDuringGalleryJumpCannotReopenIt() async throws {
        let model = try await model()
        let root = try post(10), original = try post(12, thread: 10)
        model.posts = [root]
        await exerciseThreadJump(model, root: root, original: original, dismissDuringRead: true)
    }

    private func exerciseThreadJump(_ model: NativeChatPreviewModel, root: ChatPost, original: ChatPost,
                                    dismissDuringRead: Bool) async {
        let parentRead = expectation(description: "Parent context read")
        var heldParent: GalleryProtocol?
        let replyRead = expectation(description: "Requested reply page")
        replyRead.isInverted = dismissDuringRead
        var heldReplies: GalleryProtocol?
        GalleryProtocol.history = { request, fields in
            if fields["file_type"] != nil {
                request.respond(self.page([self.row(12, thread: 10), self.row(14, thread: 10)]))
            } else if fields["thread_id"] == "10" {
                heldReplies = request
                replyRead.fulfill()
            } else {
                heldParent = request
                parentRead.fulfill()
            }
        }
        model.threadRoot = root
        model.replies = [original]
        model.draft = "Main draft"
        model.threadDrafts[root.id] = "Reply draft"
        model.openImage(original)
        await model.imageHistoryTask?.value
        model.moveViewerImage(by: 1)
        XCTAssertEqual(model.imageViewerPost?.id, 14)
        XCTAssertTrue(model.jumpFromImageViewer())
        await fulfillment(of: [parentRead], timeout: 2)
        XCTAssertNil(model.imageViewerPost)
        XCTAssertEqual(model.threadRoot?.id, root.id)
        XCTAssertEqual(model.replyDraft, "Reply draft")
        XCTAssertEqual(model.replies.map(\.id), [original.id])
        if dismissDuringRead { model.dismissThread() }
        heldParent?.respond(page([row(10)]))
        await fulfillment(of: [replyRead], timeout: dismissDuringRead ? 0.15 : 2)
        if !dismissDuringRead {
            XCTAssertEqual(model.threadRoot?.id, root.id)
            XCTAssertEqual(model.replies.map(\.id), [original.id])
            XCTAssertEqual(model.replyDraft, "Reply draft")
        }
        heldReplies?.respond(page([row(12, thread: 10), row(14, thread: 10)]))
        await model.historyTask?.value
        XCTAssertEqual(model.threadRoot?.id, dismissDuringRead ? nil : root.id)
        XCTAssertEqual(model.nativeThreadScrollPostID, dismissDuringRead ? nil : 14)
        XCTAssertFalse(model.loadingThread)
        XCTAssertEqual(model.draft, "Main draft")
        XCTAssertEqual(model.threadDrafts[root.id], "Reply draft")
    }

    func testGalleryJumpClosesThreadWhenTheServerNoLongerHasItsParent() async throws {
        let model = try await model(), root = try post(10), reply = try post(12, thread: 10)
        model.posts = [root]
        model.threadRoot = root
        model.replies = [reply]
        model.threadDrafts[root.id] = "Keep this reply draft"
        GalleryProtocol.history = { request, fields in
            let rows = fields["file_type"] == nil ? [] : [self.row(12, thread: 10)]
            if fields["file_type"] == nil { XCTAssertNil(fields["thread_id"]) }
            request.respond(self.page(rows))
        }
        model.openImage(reply)
        await model.imageHistoryTask?.value
        XCTAssertTrue(model.jumpFromImageViewer())
        await model.historyTask?.value
        XCTAssertNil(model.threadRoot)
        XCTAssertTrue(model.messageContextUnavailable)
        XCTAssertTrue(model.replies.isEmpty)
        XCTAssertEqual(model.threadDrafts[root.id], "Keep this reply draft")
    }

    func testThreadRootAndLibraryStayIsolatedWhileReplyHistoryIncludesThreadID() async throws {
        var requests:[String:String] = [:];var count = 0
        GalleryProtocol.history = { request,fields in count += 1;requests = fields;request.respond(self.page([self.row(11,thread:10),self.row(12,thread:10)])) }
        let model = try await model(),root = try post(10),reply = try post(12,thread:10)
        model.threadRoot = root;model.replies = [reply]
        model.openImage(root);await model.imageHistoryTask?.value;XCTAssertEqual(count,0);XCTAssertEqual(model.imageViewerCount,1)
        model.openImage(reply);await model.imageHistoryTask?.value
        XCTAssertEqual(requests["thread_id"],"10");XCTAssertEqual(model.imageViewerCount,2);XCTAssertEqual(model.imageViewerPost?.id,12)
        model.closeImageViewer();model.threadRoot = nil
        model.openLibraryImage(root,context:[root]);await model.imageHistoryTask?.value
        XCTAssertEqual(count,1);XCTAssertEqual(model.imageViewerCount,1)
    }
    private func searchChannel(_ id:Int,overrides:[String:Any] = [:]) throws -> ChatChannel {
        var fields:[String:Any] = ["channel_id":id,"name":"Synthetic \(id)","type":"public","encrypted":false,"is_joined":true,"unread":0]
        fields.merge(overrides,uniquingKeysWith:{ _,new in new });return try JSONDecoder().decode(ChatChannel.self,from:JSONSerialization.data(withJSONObject:fields))
    }
    private func searchPost(_ id:Int,channel:Int = 93,image:Bool = true,thread:Int = 0) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:row(id,channel:channel,thread:thread,image:image)))
    }
    func testSearchGalleryPreservesMixedConversationResultOrderAndUnsentDraft() async throws {
        let model = try await model(),a = try searchPost(20,channel:94),b = try searchPost(5),owner = UUID()
        model.channels.append(try searchChannel(94));model.posts = [b];model.draft = "Keep this unsent text";var historyReads = 0
        GalleryProtocol.history = { _,_ in historyReads += 1 }
        model.openSearchImage(a,context:[a,b],owner:owner);await model.imageViewerTask?.value
        XCTAssertEqual(model.searchImageOwner,owner);XCTAssertEqual(model.imageViewerPost?.channel_id,94);XCTAssertEqual(model.selection,93);XCTAssertEqual(model.imageViewerPosition,1);XCTAssertEqual(model.imageViewerCount,2)
        XCTAssertNotNil(model.imageViewerImage);XCTAssertEqual(historyReads,0)
        model.moveViewerImage(by:1);XCTAssertEqual(model.imageViewerPost?.id,5);model.moveViewerImage(by:-1);XCTAssertEqual(model.imageViewerPost?.id,20)
        XCTAssertEqual(model.draft,"Keep this unsent text");XCTAssertEqual(model.posts.map(\.id),[5])
    }
    private func versionedPhoto(id: Int = 20, fileID: Int, revision: Int, caption: String = "Photo") throws -> ChatPost {
        var fields = row(id)
        fields["file_props"] = ["name": "Photo.png", "size": 64, "is_image": true, "id": fileID]
        fields["update_at"] = revision
        fields["message"] = caption
        return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testResultPageUpdatesUnselectedPhotoAndSkipsDeletedThreadInBothDirections() async throws {
        let model = try await model()
        let first = try versionedPhoto(id: 10, fileID: 1, revision: 100)
        let reply = try post(13, thread: 12)
        let old = try versionedPhoto(id: 14, fileID: 2, revision: 100)
        let fresh = try versionedPhoto(id: 14, fileID: 3, revision: 105, caption: "Replacement photo")
        let last = try post(16)
        func deletion(channel: Int) throws -> ChatPost {
            try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row(12, channel: channel, deleted: true)))
        }
        for files in [false, true] {
            let context = [first, reply, old, last]
            if files { model.openLibraryImage(first, context: context) }
            else { model.openSearchImage(first, context: context, owner: UUID()) }
            await model.imageViewerTask?.value
            let displayed = try XCTUnwrap(model.imageViewerImage)
            model.reconcileResultAttachments(.init(scopedPosts: [try deletion(channel: 94)], position: .init()))
            XCTAssertEqual(model.imageViewerCount, 4)
            model.reconcileResultAttachments(.init(scopedPosts: [try deletion(channel: 93), fresh], position: .init()))
            XCTAssertTrue(model.imageViewerImage === displayed)
            XCTAssertEqual(model.imageViewerCount, 3)
            model.moveViewerImage(by: 1)
            XCTAssertEqual(model.imageViewerPost?.file_props?.id, "3")
            XCTAssertEqual(model.imageViewerPost?.message, "Replacement photo")
            model.moveViewerImage(by: -1)
            XCTAssertEqual(model.imageViewerPost?.id, first.id)
            XCTAssertTrue(model.deletedPostIDs.isEmpty)
            model.closeImageViewer()
        }
    }

    func testOlderGalleryPageCannotRestoreRemovedNeighborOrNewSiblingOfDeletedRoot() async throws {
        let model = try await model()
        let first = try post(10), reply = try post(13, thread: 12), sibling = try post(15, thread: 12)
        let old = try versionedPhoto(id: 16, fileID: 2, revision: 100), last = try post(17)
        var changed = row(16, image: false)
        changed["update_at"] = 103
        let document = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: changed))
        let root = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row(12, deleted: true)))
        var loads = 0
        model.openLibraryImage(first, context: [first, reply, old], hasMore: true) {
            loads += 1
            return .init(posts: [first, reply, sibling, old, last], hasMore: false, cursor: 5)
        }
        model.reconcileResultAttachments(.init(scopedPosts: [root, document], position: .init()))
        XCTAssertEqual(model.imageViewerCount, 1)
        model.moveViewerImage(by: 1)
        await model.imageHistoryTask?.value
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(model.imageViewerPost?.id, last.id)
        XCTAssertEqual(model.imageViewerCount, 2)
        model.moveViewerImage(by: -1)
        XCTAssertEqual(model.imageViewerPost?.id, first.id)
        model.closeImageViewer()
        model.openLibraryImage(reply, context: [first, reply])
        XCTAssertEqual(model.imageViewerPost?.id, reply.id)
    }

    func testStaleCollectionPhotoClickPreservesTheOpenViewerWithoutReadingAnotherFile() async throws {
        let model = try await model(), original = try versionedPhoto(fileID: 1, revision: 100)
        let replacement = try versionedPhoto(fileID: 2, revision: 101)
        let other = try searchPost(30), owner = UUID()
        model.openSearchImage(other, context: [other], owner: owner)
        await model.imageViewerTask?.value
        let raster = try XCTUnwrap(model.imageViewerImage)
        var reads = 0
        GalleryProtocol.attachment = { request, _ in reads += 1; request.respond(GalleryProtocol.png, mime: "image/png") }
        defer { GalleryProtocol.attachment = nil }
        model.openSearchImage(original, context: [replacement], owner: UUID())
        await model.imageViewerTask?.value
        model.openLibraryImage(original, context: [replacement])
        await model.imageViewerTask?.value
        model.posts = [replacement]
        model.openSearchImage(original, context: [original], owner: UUID())
        await model.imageViewerTask?.value
        model.openLibraryImage(original, context: [original])
        await model.imageViewerTask?.value
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(model.imageViewerPost?.id, other.id)
        XCTAssertEqual(model.searchImageOwner, owner)
        XCTAssertTrue(model.imageViewerImage === raster)
    }

    func testCollectionPhotoUsesNewerCaptionAndAllowsNewFileAheadOfTimeline() async throws {
        let model = try await model(), original = try versionedPhoto(fileID: 1, revision: 100)
        let revised = try versionedPhoto(fileID: 1, revision: 101, caption: "Revised caption")
        let replacement = try versionedPhoto(fileID: 2, revision: 102)
        model.posts = [revised]
        model.openLibraryImage(original, context: [original])
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.message, revised.message)
        model.openSearchImage(original, context: [revised], owner: UUID())
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.message, revised.message)
        model.openLibraryImage(replacement, context: [replacement])
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.file_props?.id, "2")
        XCTAssertNotNil(model.imageViewerImage)
    }

    func testResultThumbnailShowsNewerFileBeforeReaderCatchUpAndRejectsSupersededResult() async throws {
        let model = try await model()
        let old = try versionedPhoto(fileID: 1, revision: 100)
        let new = try versionedPhoto(fileID: 2, revision: 101)
        let captionEdit = try versionedPhoto(fileID: 2, revision: 102, caption: "Revised")
        var reads = 0
        GalleryProtocol.attachment = { request, _ in
            reads += 1
            request.respond(GalleryProtocol.png, mime: "image/png")
        }
        defer { GalleryProtocol.attachment = nil }
        model.posts = [old]
        let first = await model.thumbnail(for: old)
        let second = await model.thumbnail(for: new)
        let replacement = try XCTUnwrap(second)
        XCTAssertFalse(first === replacement)
        model.posts = [captionEdit]
        XCTAssertNil(model.cachedThumbnail(for: old))
        XCTAssertTrue(model.cachedThumbnail(for: new) === replacement)
        let retained = await model.thumbnail(for: captionEdit)
        XCTAssertTrue(retained === replacement)
        XCTAssertEqual(reads, 2)
        model.posts = [try versionedPhoto(fileID: 3, revision: 103)]
        let obsolete = await model.thumbnail(for: new)
        XCTAssertNil(obsolete)
        XCTAssertEqual(reads, 2)
    }

    func testDetachedOriginalRejectsOldFileWhenTimelineAndOpenThreadHaveDifferentRootRevisions() async throws {
        let model = try await model()
        let old = try versionedPhoto(fileID: 1, revision: 100)
        let current = try versionedPhoto(fileID: 2, revision: 101)
        for timelineHasNewerFile in [true, false] {
            model.posts = [timelineHasNewerFile ? current : old]
            model.threadRoot = timelineHasNewerFile ? old : current
            XCTAssertNil(model.originalWindow(for: .current(old), style: .dark))
        }
    }

    func testCollectionPhotoChangedDuringReadCannotPublishObsoleteImage() async throws {
        let model = try await model(), original = try versionedPhoto(fileID: 1, revision: 100)
        let replacement = try versionedPhoto(fileID: 2, revision: 101)
        let started = expectation(description: "Gallery image request started")
        var held: GalleryProtocol?
        GalleryProtocol.attachment = { request, _ in held = request; started.fulfill() }
        defer { GalleryProtocol.attachment = nil }
        model.posts = [original]
        model.openSearchImage(original, context: [original], owner: UUID())
        await fulfillment(of: [started], timeout: 2)
        model.posts = [replacement]
        try XCTUnwrap(held).respond(GalleryProtocol.png, mime: "image/png")
        await model.imageViewerTask?.value
        XCTAssertNil(model.imageViewerPost)
        XCTAssertNil(model.imageViewerImage)
        XCTAssertNil(model.searchImageOwner)
    }

    private func pollPhoto(_ id: Int) throws -> ChatPost {
        var fields = row(id)
        fields["type"] = "vote"
        return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testSearchGallerySkipsPollPhotosInBothDirectionsButOpensAClickedPoll() async throws {
        let model = try await model(), first = try searchPost(11), last = try searchPost(2)
        let poll = try pollPhoto(9), rows = [try pollPhoto(12), first, poll, last, try pollPhoto(1)]
        let owner = UUID()
        model.openSearchImage(first, context: rows, owner: owner)
        XCTAssertFalse(model.canViewPreviousImage)
        XCTAssertEqual(model.imageViewerCount, 2)
        model.moveViewerImage(by: 1)
        XCTAssertEqual(model.imageViewerPost?.id, last.id)
        XCTAssertFalse(model.canViewNextImage)
        model.openSearchImage(poll, context: rows, owner: owner)
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, poll.id)
        XCTAssertNotNil(model.imageViewerImage)
        XCTAssertTrue(model.canViewPreviousImage)
        XCTAssertTrue(model.canViewNextImage)
        model.moveViewerImage(by: -1)
        XCTAssertEqual(model.imageViewerPost?.id, first.id)
        model.moveViewerImage(by: 1)
        XCTAssertEqual(model.imageViewerPost?.id, last.id)
        model.moveViewerImage(by: -1)
        XCTAssertEqual(model.imageViewerPost?.id, first.id)
        XCTAssertEqual(model.imageViewerCount, 2)
    }

    func testSearchGalleryPagesPastPollPhotosFromAClickedPoll() async throws {
        let model = try await model(), clicked = try pollPhoto(20), other = try pollPhoto(19)
        let next = try searchPost(17)
        var calls = 0
        model.openSearchImage(clicked, context: [clicked], owner: UUID(), hasMore: true) {
            calls += 1
            if calls == 1 { return .init(posts: [clicked, other], hasMore: true, cursor: 25) }
            return .init(posts: [clicked, other, next], hasMore: false, cursor: 50)
        }
        model.moveViewerImage(by: 1)
        await model.imageHistoryTask?.value
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(model.imageViewerPost?.id, next.id)
        XCTAssertEqual(model.imageViewerCount, 1)
        XCTAssertFalse(model.canViewPreviousImage)
        XCTAssertFalse(model.canViewNextImage)
    }

    func testSearchGalleryRejectsUnavailableSourcesAndConflictingClickedIdentity() async throws {
        let model = try await model(),a = try searchPost(1),other = try searchPost(1,channel:94),owner = UUID();model.channels.append(try searchChannel(94))
        model.openSearchImage(a,context:[a,other],owner:owner);XCTAssertNil(model.imageViewerPost)
        let nonimage = try searchPost(2,image:false);model.openSearchImage(nonimage,context:[nonimage],owner:owner);XCTAssertNil(model.imageViewerPost)
        for override in [["encrypted":true],["is_joined":false],["is_closed":true],["hide_global_at":1000]] as [[String:Any]] {
            model.channels = [try searchChannel(93,overrides:override)];model.openSearchImage(a,context:[a],owner:owner);XCTAssertNil(model.imageViewerPost)
        }
        model.channels = [try searchChannel(93)];model.signOutLocally();model.openSearchImage(a,context:[a],owner:owner);XCTAssertNil(model.imageViewerPost)
    }
    func testSearchImagePaginationSkipsMixedNonimagePagesAndKeepsRawResultOrder() async throws {
        let model = try await model(),first = try searchPost(10),next = try searchPost(8,channel:94),owner = UUID(),text = try searchPost(9,image:false)
        model.channels.append(try searchChannel(94));var calls = 0
        model.openSearchImage(first,context:[first],owner:owner,hasMore:true) {
            calls += 1
            if calls == 1 { return .init(posts:[first,text],hasMore:true,cursor:25) }
            return .init(posts:[first,text,next],hasMore:false,cursor:50)
        }
        model.moveViewerImage(by:1);await model.imageHistoryTask?.value
        XCTAssertEqual(calls,2);XCTAssertEqual(model.imageViewerPost?.id,8);XCTAssertEqual(model.imageViewerPost?.channel_id,94);XCTAssertEqual(model.imageViewerCount,2);XCTAssertFalse(model.canViewNextImage);XCTAssertEqual(model.selection,93)
    }
    func testLateSearchGalleryPageCannotReplaceNewOwnerOrReopenAfterClose() async throws {
        let model = try await model(),first = try searchPost(10),next = try searchPost(20,channel:94),newOwner = UUID();model.channels.append(try searchChannel(94))
        var resume:CheckedContinuation<ChatLibraryImagePage,Never>?;let began = expectation(description:"Search page held")
        model.openSearchImage(first,context:[first],owner:UUID(),hasMore:true) { began.fulfill();return await withCheckedContinuation { resume = $0 } }
        model.moveViewerImage(by:1);await fulfillment(of:[began],timeout:1);let old = model.imageHistoryTask
        model.closeImageViewer();model.openSearchImage(next,context:[next],owner:newOwner)
        resume?.resume(returning:.init(posts:[first,next],hasMore:false,cursor:25));await old?.value
        XCTAssertEqual(model.searchImageOwner,newOwner);XCTAssertEqual(model.imageViewerPost?.id,20);XCTAssertEqual(model.imageViewerCount,1)
    }
    func testSearchGalleryPrunesRevokedConversationsAndCannotNavigateBackToThem() async throws {
        let model = try await model(),a = try searchPost(10),b = try searchPost(20,channel:94);model.channels.append(try searchChannel(94))
        model.openSearchImage(a,context:[a,b],owner:UUID());XCTAssertEqual(model.imageViewerCount,2)
        model.channels = [try searchChannel(93),try searchChannel(94,overrides:["is_joined":false])]
        XCTAssertEqual(model.imageViewerCount,1);XCTAssertFalse(model.canViewNextImage)
        model.channels = [try searchChannel(93,overrides:["is_closed":true])]
        XCTAssertNil(model.imageViewerPost);XCTAssertNil(model.searchImageOwner)
    }
    func testSearchImageSourceJumpSelectsCorrectChannelAndOriginalThreadAnchor() async throws {
        let model = try await model(),reply = try searchPost(20,channel:94,thread:10);model.channels.append(try searchChannel(94))
        model.openSearchImage(reply,context:[reply],owner:UUID());XCTAssertEqual(model.selection,93)
        XCTAssertTrue(model.jumpFromImageViewer());XCTAssertEqual(model.selection,94);XCTAssertNil(model.imageViewerPost);XCTAssertNil(model.searchImageOwner)
        var requests:[[String:String]] = []
        GalleryProtocol.history = { request,fields in requests.append(fields);request.respond(self.page([])) }
        model.loadSelection();await model.historyTask?.value
        XCTAssertEqual(requests.first?["channel_id"],"94");XCTAssertEqual(requests.first?["post_id"],"10")
    }

}

private final class GalleryProtocol: URLProtocol {
    static var history: ((GalleryProtocol,[String:String])->Void)?
    static var attachment: ((GalleryProtocol,[String:String])->Void)?
    static var png = Data()
    static var fileContents:Data?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.lastPathComponent == "SYNO.API.Info" {
            respond(Data(#"{"success":true,"data":{"SYNO.Chat.Post":{"path":"entry.cgi","minVersion":1,"maxVersion":5,"requestFormat":"JSON"},"SYNO.Chat.Post.File":{"path":"entry.cgi","minVersion":1,"maxVersion":2,"requestFormat":"JSON"}}}"#.utf8));return
        }
        let historyRequest = request.url!.lastPathComponent == "SYNO.Chat.Post"
        if historyRequest || Self.attachment != nil {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream,data.isEmpty { stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:4096);while stream.hasBytesAvailable { let n = stream.read(&buffer,maxLength:buffer.count);if n <= 0 { break };data.append(contentsOf:buffer.prefix(n)) } }
            var components = URLComponents();components.percentEncodedQuery = String(decoding:data,as:UTF8.self)
            let handler = historyRequest ? Self.history : Self.attachment
            handler?(self,Dictionary((components.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{$1}));return
        }
        if let file = Self.fileContents {
            if file.starts(with:"GIF8".utf8) { respond(file,mime:"image/gif") }
            else if file.starts(with:[0x89,0x50,0x4e,0x47]) { respond(file,mime:"image/png") }
            else if file.starts(with:"RIFF".utf8) { respond(file,mime:"image/webp") }
            else { respond(file,mime:"text/plain") }
        } else { respond(Self.png,mime:"image/png") }
    }
    func respond(_ data:Data,mime:String = "application/json") {
        var headers = ["Content-Type": mime]
        if mime == "application/pdf" { headers["Content-Disposition"] = "attachment; filename=Reading.pdf" }
        if mime == "image/png" { headers["Content-Disposition"] = "attachment; filename=synthetic.png" }
        if mime == "image/gif" { headers["Content-Disposition"] = "attachment; filename=fixture.gif" }
        if mime == "image/webp" { headers["Content-Disposition"] = "attachment; filename=fixture.webp" }
        if mime == "text/plain" { headers["Content-Disposition"] = "attachment; filename=collection.txt" }
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:headers)!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
