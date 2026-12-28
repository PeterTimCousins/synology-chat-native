import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class ChatImageViewerTests: XCTestCase {
    private func post(_ id: Int64, channel: Int64 = 93, image: Bool = true, deleted: Bool = false,name:String = "synthetic.png",size:Int = 100,thread:Int64 = 0) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: [
            "post_id": id, "channel_id": channel, "creator_id": 10, "message": "Synthetic image caption",
            "type": "file", "create_at": 1000, "delete_at": deleted ? 1001 : 0, "thread_id": thread,
            "file_props": ["name": name, "is_image": image, "size": size]]))
    }
    private func network() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ImageViewerStub.self]
        return URLSession(configuration: config)
    }
    private func model(encryption: ChatEncryptionSession? = nil) async throws -> NativeChatPreviewModel {
        let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://synthetic.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                    network: network(), makeAttachmentNetwork: network)
        try await api.discover()
        let model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false, encryption: encryption)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0}"#.utf8))]
        model.selection = 93; model.connected = true; model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func png(width: Int = 1200, height: Int = 800) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
    override func tearDown() {
        ImageViewerStub.onRequest = nil; ImageViewerStub.stall = false; ImageViewerStub.onStop = nil;ImageViewerStub.mime = "image/png"
        ImageViewerStub.holdResponse = nil
        ImageViewerStub.statusCode = 200
        ImageViewerStub.networkFailure = nil
        super.tearDown()
    }

    func testViewerOpensWithInlineImageThenReusesOnlyMatchingLargePreview() async throws {
        let model = try await model()
        let target = try post(1)
        model.posts = [target]
        ImageViewerStub.payload = try png(width: 64, height: 32)
        let thumbnail = await model.thumbnail(for: target)
        XCTAssertNotNil(thumbnail)
        ImageViewerStub.payload = try png()
        model.openLibraryImage(target, context: [target])
        XCTAssertTrue(model.imageViewerImage === thumbnail)
        XCTAssertTrue(model.imageViewerLoading)
        await model.imageViewerTask?.value
        let large = try XCTUnwrap(model.imageViewerImage)
        XCTAssertEqual(large.size.width, 1200)
        model.closeImageViewer()

        model.openLibraryImage(target, context: [target])
        XCTAssertTrue(model.imageViewerImage === large)
        XCTAssertFalse(model.imageViewerLoading)
        XCTAssertNil(model.imageViewerTask)
        model.closeImageViewer()

        let replacement = try post(1, name: "different.png")
        model.posts = [replacement]
        model.openLibraryImage(replacement, context: [replacement])
        XCTAssertNil(model.imageViewerImage)
        XCTAssertTrue(model.imageViewerLoading)
        await model.imageViewerTask?.value
    }

    func testLoadingOriginalKeepsChosenZoomAndNextImageOpensAtFit() async throws {
        _ = NSApplication.shared
        let model = try await model()
        let first = try post(1), second = try post(2)
        model.posts = [first, second]
        ImageViewerStub.payload = try png(width: 1800, height: 1200)
        model.openLibraryImage(first, context: model.posts)
        await model.imageViewerTask?.value
        let host = NSHostingView(rootView: NativeImageViewer(model: model).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func control(_ label: String) -> AnyObject? {
            var elements: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = elements.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                let value: Any? = item.accessibilityValue?()
                if item.accessibilityLabel?() == label || item.accessibilityTitle?() == label
                    || value as? String == label { return item }
                elements += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }
        func settle() async throws {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        func press(_ label: String) throws {
            let action = try XCTUnwrap(control(label), label)
            XCTAssertEqual(action.accessibilityPerformPress?(), true, label)
        }
        try await settle()
        try press("Actual image size")
        try await settle()
        try press("Zoom image in")
        try await settle()
        XCTAssertNotNil(control("Image zoom 150 percent"))
        func raster(_ view: NSView) -> NativePlaybackImageView? {
            if let image = view as? NativePlaybackImageView, image.image === model.imageViewerImage { return image }
            return view.subviews.lazy.compactMap(raster).first
        }
        func visibleCenter(in image: NSView) throws -> CGPoint {
            let clip = try XCTUnwrap(image.enclosingScrollView?.contentView)
            let point = image.convert(CGPoint(x: clip.bounds.midX, y: clip.bounds.midY), from: clip)
            return CGPoint(x: point.x / image.bounds.width, y: point.y / image.bounds.height)
        }
        let preview = try XCTUnwrap(raster(host))
        let clip = try XCTUnwrap(preview.enclosingScrollView?.contentView)
        let target = preview.convert(CGPoint(x: preview.bounds.width * 0.6, y: preview.bounds.height * 0.45), to: clip)
        let viewport = clip.bounds.offsetBy(dx: target.x - clip.bounds.midX, dy: target.y - clip.bounds.midY)
        clip.scroll(to: clip.constrainBoundsRect(viewport).origin)
        try await settle()
        let center = try visibleCenter(in: preview)
        XCTAssertGreaterThan(center.x, 0.55)

        ImageViewerStub.networkFailure = URLError(.networkConnectionLost)
        try press("Load original")
        await model.imageViewerTask?.value
        try await settle()
        XCTAssertNotNil(model.imageViewerError)
        XCTAssertNotNil(control("Image zoom 150 percent"))
        ImageViewerStub.networkFailure = nil
        ImageViewerStub.payload = try png(width: 2700, height: 1800)
        try press("Retry original")
        await model.imageViewerTask?.value
        try await settle()
        XCTAssertTrue(model.imageViewerOriginal)
        XCTAssertEqual(model.imageViewerImage?.size.width, 2700)
        XCTAssertNotNil(control("Image zoom 150 percent"), "Loading more detail should keep the chosen zoom")

        let original = try XCTUnwrap(raster(host))
        let restored = try visibleCenter(in: original)
        XCTAssertEqual(restored.x, center.x, accuracy: 1 / original.bounds.width)
        XCTAssertEqual(restored.y, center.y, accuracy: 1 / original.bounds.height)

        try press("Next image")
        await model.imageViewerTask?.value
        try await settle()
        XCTAssertEqual(model.imageViewerPost?.id, second.id)
        XCTAssertEqual(try XCTUnwrap(control("Fit")).isAccessibilityEnabled?(), false)

        let middle = host.convert(CGPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        try await window.clickGallery(at: middle)
        try await window.clickGallery(at: middle, count: 2)
        try await settle()
        XCTAssertEqual(try XCTUnwrap(control("Actual image size")).isAccessibilityEnabled?(), false)
        try press("Fit")
        try await settle()

        // The surrounding canvas closes the gallery, even with another image available.
        let point = host.convert(CGPoint(x: 8, y: host.bounds.midY - 80), to: nil)
        try await window.clickGallery(at: point)
        for _ in 0..<60 where model.imageViewerPost != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(model.imageViewerPost)
    }

    func testLargePreviewRouteAndDecoderPreserveUsefulDetail() async throws {
        ImageViewerStub.payload = try png()
        let model = try await model(); let target = try post(1); model.posts = [target]
        var previewType: String?
        ImageViewerStub.onRequest = { request in
            var fields = URLComponents()
            fields.percentEncodedQuery = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let value = fields.queryItems?.first(where: { $0.name == "type" })?.value
            previewType = value
        }
        model.openImage(target)
        await model.imageViewerTask?.value
        XCTAssertEqual(previewType, String(data: try JSONEncoder().encode("XL"), encoding: .utf8))
        XCTAssertNil(model.imageViewerError)
        XCTAssertEqual(model.imageViewerImage?.size.width, 1200)
        XCTAssertEqual(NativeImagePreview.decode(ImageViewerStub.payload)?.size.width, 640)
        XCTAssertNil(NativeImagePreview.decode(ImageViewerStub.payload, maximumPixelSize: 8192))
    }

    func testAnimatedGIFUsesAuthenticatedOriginalAndRetainsFrames() async throws {
        ImageViewerStub.payload = try NativeSyntheticAnimatedImage.gif();let model = try await model(),target = try post(1,name:"synthetic.gif");model.posts = [target]
        var method:String?;ImageViewerStub.onRequest = {request in var fields = URLComponents();fields.percentEncodedQuery = String(decoding:request.httpBody ?? Data(),as:UTF8.self);method = fields.queryItems?.first {$0.name == "method"}?.value}
        model.openImage(target);await model.imageViewerTask?.value
        XCTAssertEqual(method,"get");XCTAssertEqual(model.imageViewerFrameCount,2);XCTAssertTrue(model.imageViewerOriginal);XCTAssertNil(model.imageViewerError)
        let rep = try XCTUnwrap(model.imageViewerImage?.representations.compactMap {$0 as? NSBitmapImageRep}.first)
        rep.setProperty(.currentFrame,withValue:0);let first = rep.colorAt(x:180,y:10)
        rep.setProperty(.currentFrame,withValue:1);XCTAssertNotEqual(first,rep.colorAt(x:180,y:10))
        model.closeImageViewer();XCTAssertEqual(model.imageViewerFrameCount,1);XCTAssertFalse(model.imageViewerOriginal);XCTAssertNil(model.imageViewerImage)
    }
    func testFilesGalleryOpensLongAnimationOnDemandAndSavesEveryFrame() async throws {
        let bytes = try NativeSyntheticAnimatedImage.gif(frames:241,width:16,height:12)
        ImageViewerStub.mime = "image/gif"
        ImageViewerStub.payload = bytes
        let model = try await model()
        let target = try post(1,name:"long.gif",size:bytes.count)
        model.openLibraryImage(target,context:[target])
        await model.imageViewerTask?.value
        let image = try XCTUnwrap(model.imageViewerImage)
        XCTAssertEqual(image.size, NSSize(width: 16, height: 12))
        XCTAssertEqual(model.imageViewerFrameCount, 241)
        XCTAssertEqual(image.playbackFrames?.frames.count, 1)
        XCTAssertNil(model.imageViewerError)
        XCTAssertEqual(model.imageViewerQuality, .original)

        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at:destination) }
        await model.saveAttachment(target,chooseDestination:{ _ in destination })
        XCTAssertEqual(try Data(contentsOf:destination),bytes)
    }

    func testLargeGIFRequestsOnlyTheXLThumbnailWhenItsOriginalExceedsTheTransferLimit() async throws {
        let model = try await model()
        let target = try post(1,name:"large.gif",size:NativeViewerImage.maximumBytes+1)
        ImageViewerStub.payload = try png(width:48,height:32)
        var calls:[[String:String]] = []
        ImageViewerStub.onRequest = { request in
            var form = URLComponents()
            form.percentEncodedQuery = String(decoding:request.httpBody ?? Data(),as:UTF8.self)
            calls.append(Dictionary(uniqueKeysWithValues:(form.queryItems ?? []).map { ($0.name,$0.value ?? "") }))
        }
        model.openLibraryImage(target,context:[target])
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerImage?.size,NSSize(width:48,height:32))
        XCTAssertEqual(model.imageViewerQuality,.limitedPreview)
        XCTAssertNil(model.imageViewerError)
        model.viewOriginalImage()
        XCTAssertNil(model.imageViewerTask)
        XCTAssertEqual(calls.map { $0["method"] },["thumbnail"])
        XCTAssertEqual(calls.first?["type"],"\"XL\"")
    }

    func testInlineThumbnailRetainsSmallGIFAnimationAndCachesIt() async throws {
        ImageViewerStub.payload = try NativeSyntheticAnimatedImage.gif()
        let model = try await model(), target = try post(1,name:"synthetic.gif")
        var reads = 0
        ImageViewerStub.onRequest = { _ in reads += 1 }
        let loaded = await model.thumbnail(for:target)
        let image = try XCTUnwrap(loaded)
        let frames = image.representations.compactMap { $0 as? NSBitmapImageRep }.first?.value(forProperty:.frameCount) as? Int ?? 1
        XCTAssertEqual(frames,2,"The ordinary timeline thumbnail must retain the GIF's animation")
        let cached = await model.thumbnail(for:target)
        XCTAssertTrue(cached === image)
        XCTAssertEqual(reads,1)
    }
    func testReplacingAttachmentDuringThumbnailReadDoesNotPublishTheOldImage() async throws {
        let model = try await model()
        let old = try post(1, name: "first.png", size: 100)
        let replacement = try post(1, name: "second.png", size: 200)
        model.posts = [old]
        ImageViewerStub.payload = try png(width: 48, height: 32)
        let started = expectation(description: "First thumbnail in flight")
        var finishFirst: (() -> Void)?
        ImageViewerStub.holdResponse = { finish in finishFirst = finish; started.fulfill() }
        let firstRead = Task { await model.thumbnail(for: old) }
        await fulfillment(of: [started], timeout: 2)
        let finish = try XCTUnwrap(finishFirst)
        model.posts = [replacement]
        ImageViewerStub.holdResponse = nil
        finish()
        let obsolete = await firstRead.value
        XCTAssertNil(obsolete)
        XCTAssertNil(model.cachedThumbnail(for: replacement))
        ImageViewerStub.payload = try png(width: 96, height: 64)
        let current = await model.thumbnail(for: replacement)
        XCTAssertEqual(current?.size, NSSize(width: 96, height: 64))
        XCTAssertNil(model.cachedThumbnail(for: old))
    }

    func testFileIDDistinguishesIdenticallyNamedImagesAndCaptionEditsReuseTheRaster() async throws {
        func version(_ id: Any, _ caption: String) throws -> ChatPost {
            let row: [String: Any] = ["post_id": 1, "channel_id": 93, "creator_id": 10, "create_at": 1000,
                                      "type": "file", "message": caption,
                                      "file_props": ["id": id, "name": "Photo.png", "size": 100, "is_image": true]]
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let model = try await model()
        let first = try version(7, "Original caption")
        let edited = try version("7", "Edited caption")
        let replacement = try version(8, "Edited caption")
        var reads = 0
        ImageViewerStub.onRequest = { _ in reads += 1 }
        ImageViewerStub.payload = try png(width: 48, height: 32)
        model.posts = [first]
        let initial = await model.thumbnail(for: first)
        XCTAssertNotNil(initial)
        model.posts = [edited]
        let retained = await model.thumbnail(for: edited)
        XCTAssertTrue(retained === initial)
        model.posts = [replacement]
        XCTAssertNil(model.cachedThumbnail(for: edited))
        XCTAssertNil(model.cachedThumbnail(for: replacement))
        ImageViewerStub.payload = try png(width: 96, height: 64)
        let next = await model.thumbnail(for: replacement)
        XCTAssertEqual(next?.size, NSSize(width: 96, height: 64))
        XCTAssertEqual(reads, 2)
    }

    func testCachedThumbnailRequiresCurrentMembership() async throws {
        ImageViewerStub.payload = try png(width: 32, height: 24)
        let model = try await model()
        let target = try post(1)
        model.posts = [target]
        let image = await model.thumbnail(for: target)
        XCTAssertNotNil(image)
        let noMembership = Data(#"{"channel_id":93,"name":"Synthetic","type":"private","encrypted":false,"unread":0,"is_joined":false}"#.utf8)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: noMembership)]
        XCTAssertFalse(model.canBrowseConversationContent(target.channel_id))
        XCTAssertNil(model.cachedThumbnail(for: target))
        let afterLeaving = await model.thumbnail(for: target)
        XCTAssertNil(afterLeaving)
    }

    func testMountedOrdinaryPhotoRetriesWhenEncryptionLocksDuringItsFirstRead() async throws {
        try await checkMountedPhotoRecovery(reconnect: false)
    }

    func testMountedPhotoRetriesAfterItsNetworkConnectionReturns() async throws {
        try await checkMountedPhotoRecovery(reconnect: true)
    }

    private func checkMountedPhotoRecovery(reconnect: Bool) async throws {
        let model = try await model()
        let target = try post(1)
        model.posts = [target]
        ImageViewerStub.payload = try png(width: 48, height: 32)
        let started = expectation(description: "First thumbnail requested")
        if reconnect {
            ImageViewerStub.networkFailure = URLError(.notConnectedToInternet)
            ImageViewerStub.onRequest = { _ in started.fulfill() }
        } else {
            ImageViewerStub.holdResponse = { _ in started.fulfill() }
        }

        let row = NativePostThumbnail(post: target, model: model) { image in
            if let image { NativeInlineImageView(image: image, label: "Photo") }
            else { Color.clear }
        }
        let host = NSHostingView(rootView: row)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        await fulfillment(of: [started], timeout: 2)
        if reconnect {
            // Let the first read finish while the server is still offline.
            ImageViewerStub.onRequest = nil
            let offline = await model.thumbnail(for: target)
            XCTAssertNil(offline)
            ImageViewerStub.networkFailure = nil
            model.resyncAfterConnection()
        } else {
            ImageViewerStub.holdResponse = nil
            model.lockEncryption(reload: false)
        }

        func displayedPhoto(in view: NSView) -> NSImage? {
            if let raster = view as? NativeInlineImageRaster { return raster.image }
            return view.subviews.lazy.compactMap(displayedPhoto).first
        }
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if let image = displayedPhoto(in: host) {
                XCTAssertEqual(image.size, NSSize(width: 48, height: 32))
                XCTAssertTrue(model.cachedThumbnail(for: target) === image)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The photo stayed blank in its mounted row after recovery")
    }

    func testRecycledThumbnailRowSharesOneReadWithItsReplacement() async throws {
        ImageViewerStub.payload = try png(width: 48, height: 32)
        let model = try await model()
        let target = try post(1)
        let started = expectation(description: "Thumbnail request held")
        var resume: (() -> Void)?
        var reads = 0
        ImageViewerStub.onRequest = { _ in reads += 1 }
        ImageViewerStub.holdResponse = { finish in
            resume = finish
            started.fulfill()
        }

        let first = Task { await model.thumbnail(for: target) }
        await fulfillment(of: [started], timeout: 2)
        let finish = try XCTUnwrap(resume)
        ImageViewerStub.holdResponse = nil
        first.cancel()
        let replacement = Task { await model.thumbnail(for: target) }
        finish()

        let discarded = await first.value
        let displayed = await replacement.value
        XCTAssertNil(discarded)
        let image = try XCTUnwrap(displayed)
        XCTAssertEqual(image.size.width, 48)
        XCTAssertTrue(model.cachedThumbnail(for: target) === image)
        XCTAssertEqual(reads, 1)
    }

    func testSignOutCancelsSharedThumbnailAndDiscardsItsResult() async throws {
        let model = try await model()
        let target = try post(1)
        let started = expectation(description: "Thumbnail started")
        let stopped = expectation(description: "Thumbnail stopped")
        ImageViewerStub.stall = true
        ImageViewerStub.onRequest = { _ in started.fulfill() }
        ImageViewerStub.onStop = { stopped.fulfill() }
        let load = Task { await model.thumbnail(for: target) }
        await fulfillment(of: [started], timeout: 2)
        model.signOutLocally()
        await fulfillment(of: [stopped], timeout: 2)
        let result = await load.value
        XCTAssertNil(result)
        XCTAssertNil(model.cachedThumbnail(for: target))
    }

    func testFullSizeRetainsPixelsBeyondThumbnailLimit() async throws {
        ImageViewerStub.payload = try png(width:6000,height:2);let model = try await model(),target = try post(1);model.posts = [target]
        model.openImage(target);await model.imageViewerTask?.value;XCTAssertEqual(model.imageViewerImage?.size.width,4096)
        model.viewOriginalImage();await model.imageViewerTask?.value;XCTAssertEqual(model.imageViewerImage?.size.width,6000);XCTAssertTrue(model.imageViewerOriginal);XCTAssertEqual(model.imageViewerFrameCount,1)
    }
    func testLoadingAndRetryingOriginalKeepsTheDisplayedPreview() async throws {
        ImageViewerStub.payload = try png(width: 64, height: 32)
        let model = try await model()
        let target = try post(1)
        model.openLibraryImage(target, context: [target])
        await model.imageViewerTask?.value
        let preview = try XCTUnwrap(model.imageViewerImage)

        ImageViewerStub.networkFailure = URLError(.networkConnectionLost)
        model.viewOriginalImage()
        XCTAssertTrue(model.imageViewerLoading)
        XCTAssertTrue(model.imageViewerImage === preview)
        XCTAssertFalse(model.imageViewerOriginal)
        await model.imageViewerTask?.value
        XCTAssertTrue(model.imageViewerImage === preview)
        XCTAssertFalse(model.imageViewerOriginal)
        XCTAssertNotNil(model.imageViewerError)

        ImageViewerStub.networkFailure = nil
        ImageViewerStub.payload = Data("unreadable original".utf8)
        model.retryViewerImage()
        await model.imageViewerTask?.value
        XCTAssertTrue(model.imageViewerImage === preview)
        XCTAssertFalse(model.imageViewerOriginal)
        XCTAssertNotNil(model.imageViewerError)

        ImageViewerStub.payload = try png(width: 6000, height: 2)
        model.retryViewerImage()
        XCTAssertTrue(model.imageViewerImage === preview)
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerImage?.size.width, 6000)
        XCTAssertTrue(model.imageViewerOriginal)
        XCTAssertNil(model.imageViewerError)
    }

    func testRejectedOriginalRequestRemovesThePreview() async throws {
        ImageViewerStub.payload = try png(width: 64, height: 32)
        let model = try await model()
        let target = try post(1)
        model.posts = [target]
        let thumbnail = await model.thumbnail(for: target)
        XCTAssertNotNil(thumbnail)
        model.openLibraryImage(target, context: [target])
        await model.imageViewerTask?.value
        XCTAssertNotNil(model.imageViewerImage)

        ImageViewerStub.statusCode = 403
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        XCTAssertNil(model.imageViewerImage)
        XCTAssertNotNil(model.imageViewerError)
        XCTAssertNil(model.cachedThumbnail(for: target))
        model.closeImageViewer()
        model.openLibraryImage(target, context: [target])
        XCTAssertNil(model.imageViewerImage)
        XCTAssertTrue(model.imageViewerLoading)
        await model.imageViewerTask?.value
        model.viewOriginalImage()
        await model.imageViewerTask?.value
        XCTAssertNil(model.imageViewerImage)
        ImageViewerStub.statusCode = 200
        ImageViewerStub.payload = try png(width: 6000, height: 2)
        model.retryViewerImage()
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerImage?.size.width, 6000)
        XCTAssertTrue(model.imageViewerOriginal)
    }

    func testChangingImagesDuringOriginalLoadClearsThePreviousPreview() async throws {
        ImageViewerStub.payload = try png(width: 64, height: 32)
        let model = try await model()
        let first = try post(1), second = try post(2)
        model.openLibraryImage(first, context: [first, second])
        await model.imageViewerTask?.value
        let preview = try XCTUnwrap(model.imageViewerImage)

        model.viewOriginalImage()
        let originalLoad = model.imageViewerTask
        XCTAssertTrue(model.imageViewerImage === preview)
        ImageViewerStub.payload = try png(width: 32, height: 16)
        model.moveViewerImage(by: 1)
        XCTAssertNil(model.imageViewerImage)
        await model.imageViewerTask?.value
        await originalLoad?.value
        XCTAssertEqual(model.imageViewerPost?.id, second.id)
        XCTAssertEqual(model.imageViewerImage?.size.width, 32)
        XCTAssertFalse(model.imageViewerOriginal)
    }

    func testArchiveKeepsOriginalPixelsForPanoramasWithinTheViewerBudget() throws {
        let original = try png(width:7200,height:360)
        let image = try XCTUnwrap(NativeViewerImage.decodeForDisplay(original,original:true))
        XCTAssertEqual(image.image.size,CGSize(width:7200,height:360))
        XCTAssertFalse(image.isFallbackPreview)

        let overDimensionLimit = try png(width:32769,height:16)
        let limited = try XCTUnwrap(NativeViewerImage.decodeForDisplay(overDimensionLimit,original:true))
        XCTAssertTrue(limited.isFallbackPreview)
        XCTAssertLessThanOrEqual(limited.image.size.width,4096)
    }

    func testLongGIFUsesSingleResidentPosterForPreviewAndOriginal() throws {
        let data = try NativeSyntheticAnimatedImage.gif(frames: 241, width: 1, height: 1)
        for original in [false, true] {
            let result = try XCTUnwrap(NativeViewerImage.decodeForDisplay(data, original: original))
            XCTAssertFalse(result.isFallbackPreview)
            XCTAssertEqual(result.frameCount, 241)
            XCTAssertEqual(result.image.playbackFrames?.frames.count, 1)
            XCTAssertEqual(result.image.size, NSSize(width: 1, height: 1))
        }
        XCTAssertNil(NativeViewerImage.decode(Data("invalid image".utf8), original: true))
        XCTAssertNil(NativeViewerImage.decodeForDisplay(Data(), original: true))
    }
    func testNASOctetStreamGIFThumbnailAcceptedButOtherBinaryRejected() async throws {
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://synthetic.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:network());try await api.discover()
        ImageViewerStub.mime = "application/octet-stream";ImageViewerStub.payload = try NativeSyntheticAnimatedImage.gif()
        let data = try await api.thumbnail(postID:1,size:.large);XCTAssertEqual(data,ImageViewerStub.payload)
        ImageViewerStub.payload = Data("not an image".utf8)
        do {_ = try await api.thumbnail(postID:1,size:.large);XCTFail("Non-image binary thumbnail accepted")} catch {}
    }
    func testGalleryUsesOnlyVisibleNondeletedImagesFromCurrentContext() async throws {
        ImageViewerStub.payload = try png(width: 20, height: 10)
        let model = try await model(); let first = try post(1); let second = try post(2)
        model.posts = [first, second, try post(3, image: false), try post(4, deleted: true), try post(5, channel: 94)]
        model.openImage(first); await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerCount, 2); XCTAssertFalse(model.canViewPreviousImage); XCTAssertTrue(model.canViewNextImage)
        model.moveViewerImage(by: 1); await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, 2); XCTAssertFalse(model.canViewNextImage)
        model.closeImageViewer(); XCTAssertNil(model.imageViewerImage)
        model.threadRoot = try post(10, image: false); model.replies = [try post(11, thread: 10)]
        model.openImage(model.replies[0]); await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerCount, 1)
        model.closeThread(); XCTAssertNil(model.imageViewerPost)
        model.openImage(try post(99)); XCTAssertNil(model.imageViewerPost)
    }

    func testTimelineImageActionUsesCurrentFileAndCaptionInBothTimelines() async throws {
        func revision(_ fileID: Int, _ caption: String, inThread: Bool) throws -> ChatPost {
            let record: [String: Any] = [
                "channel_id": 93, "post_id": 12, "creator_id": 10, "create_at": 1000,
                "thread_id": inThread ? 11 : 0, "type": "file", "message": caption,
                "file_props": ["id": fileID, "name": "photo.png", "size": 200, "is_image": true]
            ]
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: record))
        }
        ImageViewerStub.payload = try png(width: 32, height: 24)
        let model = try await model()
        for inThread in [false, true] {
            let previous = try revision(1, "First", inThread: inThread)
            let displayed = try revision(2, "Second", inThread: inThread)
            let edited = try revision(2, "Updated caption", inThread: inThread)
            if inThread {
                model.threadRoot = try post(11)
                model.replies = [edited]
            } else {
                model.posts = [edited]
            }
            XCTAssertTrue(model.canOpenTimelineImage(displayed))
            model.openImage(displayed)
            await model.imageViewerTask?.value
            XCTAssertEqual(model.imageViewerPost?.message, edited.message)
            let currentImage = try XCTUnwrap(model.imageViewerImage)
            XCTAssertFalse(model.canOpenTimelineImage(previous))
            model.openImage(previous)
            XCTAssertTrue(model.imageViewerImage === currentImage)
            XCTAssertEqual(model.imageViewerPost?.file_props?.id, "2")
            model.closeImageViewer()
        }
    }

    func testLeftConversationRejectsRetainedTimelineImageAction() async throws {
        let model = try await model()
        let image = try post(12)
        model.posts = [image]
        XCTAssertTrue(model.canOpenTimelineImage(image))
        let left = Data(#"{"channel_id":93,"type":"private","name":"Synthetic","is_joined":false,"encrypted":false,"unread":0}"#.utf8)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: left)]
        XCTAssertFalse(model.canOpenTimelineImage(image))
        model.openImage(image)
        XCTAssertNil(model.imageViewerPost)
        XCTAssertNil(model.imageViewerTask)
    }

    func testLibraryGalleryOpensOlderResultsWithoutReplacingTimelineAndRejectsOtherContexts() async throws {
        ImageViewerStub.payload = try png(width:20,height:10)
        let model = try await model(); let current = try post(99); model.posts = [current]
        let older = try post(1); let next = try post(2)
        model.openLibraryImage(older,context:[older,next,try post(3,channel:94),try post(4,deleted:true),try post(5,image:false)])
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id,1);XCTAssertEqual(model.imageViewerCount,2)
        XCTAssertEqual(model.posts.map(\.id),[99])
        model.moveViewerImage(by:1);await model.imageViewerTask?.value;XCTAssertEqual(model.imageViewerPost?.id,2)
        model.closeImageViewer()
        model.openLibraryImage(older,context:[next]);XCTAssertNil(model.imageViewerPost)
        model.selection = 94
        model.openLibraryImage(older,context:[older]);XCTAssertNil(model.imageViewerPost)
    }

    func testConversationLibraryDoesNotAdvertiseObscuredChatAsVisible() async throws {
        let model = try await model();model.posts = [try post(1)]
        model.updateReadingVisibility(active:true,atBottom:true)
        XCTAssertNotNil(model.notificationVisibleLocation)
        model.conversationLibraryVisible = true
        model.updateReadingVisibility(active:true,atBottom:true)
        XCTAssertNil(model.notificationVisibleLocation)
        model.conversationLibraryVisible = false
        model.updateReadingVisibility(active:true,atBottom:true)
        XCTAssertNotNil(model.notificationVisibleLocation)
    }

    func testClosingOrLockingViewerCancelsLoadAndCannotPublishLateImage() async throws {
        ImageViewerStub.payload = try png(width: 20, height: 10)
        let model = try await model(); let target = try post(1); model.posts = [target]
        for invalidate in [ { model.closeImageViewer() }, { model.lockEncryption(reload: false) }, { model.signOutLocally() } ] {
            let started = expectation(description: "Viewer request started")
            let stopped = expectation(description: "Viewer request cancelled")
            ImageViewerStub.stall = true
            ImageViewerStub.onRequest = { _ in started.fulfill() }
            ImageViewerStub.onStop = { stopped.fulfill() }
            model.openImage(target); let task = model.imageViewerTask
            await fulfillment(of: [started], timeout: 2)
            invalidate(); await task?.value
            await fulfillment(of: [stopped], timeout: 2)
            XCTAssertNil(model.imageViewerPost); XCTAssertNil(model.imageViewerImage); XCTAssertNil(model.imageViewerError)
        }
    }

    func testCorruptImageShowsRecoverableErrorAndViewerDoesNotSuppressNotifications() async throws {
        ImageViewerStub.payload = Data("Not an image".utf8)
        let model = try await model(); let target = try post(1); model.posts = [target]
        model.updateReadingVisibility(active: true, atBottom: true)
        XCTAssertNotNil(model.notificationVisibleLocation)
        model.openImage(target); await model.imageViewerTask?.value
        XCTAssertNil(model.notificationVisibleLocation); XCTAssertNotNil(model.imageViewerError)
        ImageViewerStub.payload = try png(width: 20, height: 10)
        model.retryViewerImage(); await model.imageViewerTask?.value
        XCTAssertNil(model.imageViewerError); XCTAssertNotNil(model.imageViewerImage)
        model.closeImageViewer(); model.updateReadingVisibility(active: true, atBottom: true)
        XCTAssertNotNil(model.notificationVisibleLocation)
    }

    func testEncryptedViewerUsesAuthenticatedOriginalAndLockClearsIt() async throws {
        struct CryptoFixture: Decodable { let password, publicKey, wrappedPrivateKey, wrappedChannelKey, channelKey: String }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try JSONDecoder().decode(CryptoFixture.self, from: Data(contentsOf: url))
        let encryption = ChatEncryptionSession()
        try encryption.unlock(.init(public_key: fixture.publicKey, private_key_enc: fixture.wrappedPrivateKey), password: fixture.password)
        ImageViewerStub.payload = try ChatContentCrypto.encryptAttachment(png(width: 200, height: 100), key: ChatContentCrypto.decodeBase64(fixture.channelKey))
        let model = try await model(encryption: encryption)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: [
            "channel_id": 93, "name": "Encrypted synthetic", "type": "private", "unread": 0,
            "encrypted": true, "channel_key_enc": fixture.wrappedChannelKey]))]
        let target = try post(1); model.posts = [target]
        var original = false
        ImageViewerStub.onRequest = { request in
            original = String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("method=get")
        }
        model.openImage(target); await model.imageViewerTask?.value
        XCTAssertTrue(original); XCTAssertEqual(model.imageViewerImage?.size.width, 200)
        let key = try ChatContentCrypto.decodeBase64(fixture.channelKey)
        let wireName = try ChatContentCrypto.encryptFilename("long.gif",key:key)
        let oversize = try post(2,name:wireName,size:NativeViewerImage.maximumBytes+41)
        model.posts = [target,oversize]
        var extraReads = 0
        ImageViewerStub.onRequest = { _ in extraReads += 1 }
        model.openImage(oversize)
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id,oversize.id)
        XCTAssertEqual(extraReads,0)
        XCTAssertNil(model.imageViewerImage)
        XCTAssertNotNil(model.imageViewerError)
        let bytes = try NativeSyntheticAnimatedImage.gif(frames:241,width:16,height:12)
        ImageViewerStub.payload = try ChatContentCrypto.encryptAttachment(bytes,key:key)
        let animated = try post(3,name:wireName,size:ImageViewerStub.payload.count)
        model.posts = [animated]
        model.openImage(animated)
        await model.imageViewerTask?.value
        XCTAssertEqual(extraReads,1)
        XCTAssertEqual(model.imageViewerQuality,.original)
        XCTAssertEqual(model.imageViewerImage?.size,NSSize(width:16,height:12))
        XCTAssertEqual(model.imageViewerFrameCount, 241)
        model.lockEncryption(reload: false)
        XCTAssertNil(model.imageViewerPost); XCTAssertNil(model.imageViewerImage)
        model.openImage(animated); XCTAssertNil(model.imageViewerPost)
    }

    func testChannelRemovalEnvelopeChangeAndSelectionClearVisibleImage() async throws {
        ImageViewerStub.payload = try png(width: 20, height: 10)
        let model = try await model(); let target = try post(1); model.posts = [target]
        let originalChannel = model.channels
        model.openImage(target); await model.imageViewerTask?.value
        model.channels = []
        XCTAssertNil(model.imageViewerImage); XCTAssertNil(model.imageViewerPost)
        model.channels = originalChannel
        model.openImage(target); await model.imageViewerTask?.value
        model.selection = 94
        XCTAssertNil(model.imageViewerImage); XCTAssertNil(model.imageViewerPost)
        model.selection = 93
        model.openImage(target); await model.imageViewerTask?.value
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0,"channel_key_enc":"changed-envelope"}"#.utf8))]
        XCTAssertNil(model.imageViewerImage); XCTAssertNil(model.imageViewerPost)
    }

    func testSaveAndOpenRequiresSuccessfulExplicitDestination() async throws {
        ImageViewerStub.payload = try png(width: 20, height: 10)
        let model = try await model(); let target = try post(1)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        var opened: [URL] = []
        await model.saveAttachment(target, chooseDestination: { _ in nil }, openAfterSaving: { opened.append($0); return true }, confirmOpening: { _ in .open })
        XCTAssertTrue(opened.isEmpty)
        await model.saveAttachment(target, chooseDestination: { _ in file }, openAfterSaving: { opened.append($0); return true }, confirmOpening: { _ in .open })
        XCTAssertEqual(opened, [file]); XCTAssertEqual(try Data(contentsOf: file), ImageViewerStub.payload)
    }
}

private final class ImageViewerStub: URLProtocol {
    static var statusCode = 200
    static var networkFailure: URLError?
    static var mime = "image/png"
    static var payload = Data()
    static var holdResponse: ((@escaping () -> Void) -> Void)?
    static var stall = false
    static var onRequest: ((URLRequest) -> Void)?
    static var onStop: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let discovery = request.url!.path.contains("SYNO.API.Info")
        if !discovery {
            var observed = request
            if observed.httpBody == nil, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
                observed.httpBody = bytes
            }
            Self.onRequest?(observed)
            if let error = Self.networkFailure {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            if Self.stall { return }
        }
        if !discovery, let hold = Self.holdResponse {
            hold { self.finish(discovery: false) }
        } else {
            finish(discovery: discovery)
        }
    }
    private func finish(discovery: Bool) {
        let bytes = discovery ? Data(#"{"success":true,"data":{"SYNO.Chat.Post.File":{"path":"entry.cgi","minVersion":1,"maxVersion":2,"requestFormat":"JSON"}}}"#.utf8) : Self.payload
        let headers = discovery ? ["Content-Type": "application/json"] : ["Content-Type": Self.mime, "Content-Disposition": "attachment; filename=synthetic.png"]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: discovery ? 200 : Self.statusCode, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { if Self.stall { Self.onStop?() } }
}
