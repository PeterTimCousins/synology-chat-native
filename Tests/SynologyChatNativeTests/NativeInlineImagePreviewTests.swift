import AppKit
import ImageIO
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeInlineImagePreviewTests: XCTestCase {
    func testImageFitsSmallTilesWithoutForcingAnImageSizedMinimum() throws {
        let image = try XCTUnwrap(NativeInlineImagePreview.decode(NativeSyntheticAnimatedImage.gif()))
        let raster = NativeInlineImageRaster()
        raster.image = image
        XCTAssertEqual(raster.intrinsicContentSize,.zero)
        for bounds in [CGSize(width:88,height:72),CGSize(width:320,height:240)] {
            let size = NativeInlineImageLayout.fit(image.size,proposal:.init(width:bounds.width,height:bounds.height))
            XCTAssertLessThanOrEqual(size.width,bounds.width)
            XCTAssertLessThanOrEqual(size.height,bounds.height)
            XCTAssertEqual(size.width / size.height,image.size.width / image.size.height,accuracy:0.0001)
        }
        XCTAssertEqual(NativeInlineImageLayout.fit(image.size,proposal:.zero),.zero)
        XCTAssertEqual(NativeInlineImageLayout.fit(image.size,proposal:.unspecified),image.size)
    }
    func testAttachmentMetadataReservesAspectFitSizeBeforeImageArrives() throws {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false)
        let maximum = CGSize(width: 320, height: 240)
        let cases: [(Any?, CGSize)] = [
            (["width": 1, "height": 1], CGSize(width: 70, height: 70)),
            (["width": 48, "height": 32], CGSize(width: 70, height: 70)),
            (["width": 1200, "height": 600], CGSize(width: 400, height: 200)),
            (["width": 600, "height": 1200], CGSize(width: 150, height: 300)),
            (["width": 701, "height": 333], CGSize(width: 400, height: 190)),
            (["width": 16000, "height": 1], CGSize(width: 400, height: 70)),
            (["width": 1, "height": 16000], CGSize(width: 70, height: 300)),
            (nil, maximum), ("unknown", maximum),
            (["width": 0, "height": 100], maximum),
            (["width": 100000, "height": 100000], maximum)
        ]
        for (metadata, expected) in cases {
            var file: [String: Any] = ["name": "actual.png", "is_image": true]
            file["image"] = metadata
            let object: [String: Any] = ["post_id": 41, "channel_id": 23, "creator_id": 10,
                                        "type": "file", "message": "Caption", "create_at": 1000, "file_props": file]
            let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(post.file_props?.name, "actual.png")
            let host = NSHostingController(rootView: NativeImageThumbnail(post: post, model: model))
            XCTAssertEqual(host.sizeThatFits(in: CGSize(width: 800, height: 600)), expected)
            XCTAssertLessThanOrEqual(host.sizeThatFits(in: CGSize(width: 100, height: 600)).width, 100)
        }
    }

    func testSmallGIFRetainsDistinctFramesAndAccountsForWholeAnimation() throws {
        let data = try NativeSyntheticAnimatedImage.gif()
        let image = try XCTUnwrap(NativeInlineImagePreview.decode(data))
        XCTAssertEqual(NativeInlineImagePreview.frameCount(image),2)
        XCTAssertEqual(NativeInlineImagePreview.memoryCost(image,encodedBytes:data.count),360 * 220 * 4 * 2 + data.count)
        let rep = try XCTUnwrap(image.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        rep.setProperty(.currentFrame,withValue:0)
        let first = rep.colorAt(x:180,y:10)
        rep.setProperty(.currentFrame,withValue:1)
        XCTAssertNotEqual(first,rep.colorAt(x:180,y:10))
    }

    func testTransparentGIFSubframesRestorePreviousPixelsAndClearOnlyTheirRectangle() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "GIFDisposal", withExtension: "gif", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let thumbnail = try XCTUnwrap(NativeInlineImagePreview.decode(data))
        let original = try XCTUnwrap(NativeViewerImage.decodeForDisplay(data, original: true))
        let expected: [[NSColor]] = [
            [.green, .green, .green, .green],
            [.blue, .green, .green, .green],
            [.blue, .red, .green, .green],
            [.blue, .green, .green, .yellow],
            [.red, .green, .green, .clear]
        ]
        for image in [thumbnail, original.image] {
            let playback = try XCTUnwrap(image.playbackFrames)
            XCTAssertEqual(playback.loopCount, 2)
            XCTAssertEqual(playback.frames.count, expected.count)
            for (frame, colours) in zip(playback.frames, expected) {
                let cg = try XCTUnwrap(frame.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                let bitmap = NSBitmapImageRep(cgImage: cg)
                for (x, colour) in zip([6, 18, 30, 42], colours) {
                    let actual = try XCTUnwrap(bitmap.colorAt(x: x, y: 16)?.usingColorSpace(.sRGB))
                    let reference = try XCTUnwrap(colour.usingColorSpace(.sRGB))
                    XCTAssertEqual(actual.alphaComponent, reference.alphaComponent, accuracy: 0.01)
                    if reference.alphaComponent > 0 {
                        XCTAssertEqual(actual.redComponent, reference.redComponent, accuracy: 0.25)
                        XCTAssertEqual(actual.greenComponent, reference.greenComponent, accuracy: 0.25)
                        XCTAssertEqual(actual.blueComponent, reference.blueComponent, accuracy: 0.25)
                    }
                }
            }
        }
    }

    func testLongThumbnailsBudgetThePosterAndTwoPlaybackFrames() throws {
        for (count, width, height) in [(61, 1, 1), (12, 640, 640)] {
            let data = try NativeSyntheticAnimatedImage.gif(frames: count, width: width, height: height)
            let image = try XCTUnwrap(NativeInlineImagePreview.decode(data))
            let sequence = try XCTUnwrap(image.playbackFrames)
            XCTAssertEqual(sequence.frameCount, count)
            XCTAssertEqual(sequence.frames.count, 1)
            let poster = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(NativeInlineImagePreview.memoryCost(image, encodedBytes: data.count),
                           3 * poster.bytesPerRow * poster.height + data.count)
        }
    }

    func testMountedLongThumbnailPausesOutsideTheScrollViewport() async throws {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "SeparatePosterLong", withExtension: "apng", subdirectory: "Fixtures"))
        let image = try XCTUnwrap(NativeInlineImagePreview.decode(Data(contentsOf: file)))
        XCTAssertEqual(NativeInlineImagePreview.frameCount(image), 241)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 120, height: 100))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 500))
        let raster = NativeInlineImageRaster(frame: NSRect(x: 8, y: 8, width: 48, height: 32))
        document.addSubview(raster)
        scroll.documentView = document
        let window = NSWindow(contentRect: scroll.frame, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { raster.setThumbnail(nil, playing: false); window.contentView = nil; window.close() }
        func scrollTo(_ y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        func isBlue() throws -> Bool {
            let bitmap = try XCTUnwrap(raster.bitmapImageRepForCachingDisplay(in: raster.bounds))
            raster.cacheDisplay(in: raster.bounds, to: bitmap)
            let c = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide * 3 / 4, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            return c.alphaComponent > 0.8 && c.blueComponent > c.greenComponent + 0.3
        }
        scrollTo(0)
        raster.setThumbnail(image, playing: true)
        XCTAssertFalse(raster.visibleRect.isEmpty)
        scrollTo(300)
        XCTAssertFalse(scroll.contentView.bounds.intersects(raster.convert(raster.bounds, to: scroll.contentView)), "clip \(scroll.contentView.bounds) raster \(raster.frame) document \(document.frame)")
        try await Task.sleep(for: .milliseconds(400))
        scrollTo(0)
        XCTAssertFalse(raster.visibleRect.isEmpty)
        XCTAssertFalse(try isBlue(), "Scrolling away must suspend playback while the row stays mounted")
        for _ in 0..<100 {
            if try isBlue() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("The thumbnail did not resume when the row returned to view")
    }

    func testWideAndTallAnimationsFitTheThumbnailAndRetainTheirOriginalSizeInTheGallery() throws {
        for (width, height) in [(704, 352), (515, 1029), (1920, 1080), (641, 2)] {
            let data = try NativeSyntheticAnimatedImage.gif(width: width, height: height)
            let thumbnail = try XCTUnwrap(NativeInlineImagePreview.decode(data))
            XCTAssertEqual(NativeInlineImagePreview.frameCount(thumbnail), 2)
            XCTAssertEqual(max(thumbnail.size.width, thumbnail.size.height), 640)
            let scale = 640.0 / Double(max(width, height))
            XCTAssertEqual(thumbnail.size.width, Double(width) * scale, accuracy: 1)
            XCTAssertEqual(thumbnail.size.height, Double(height) * scale, accuracy: 1)
            let gallery = try XCTUnwrap(NativeViewerImage.decodeForDisplay(data, original: true))
            XCTAssertEqual(gallery.image.size, CGSize(width: width, height: height))
            XCTAssertEqual(gallery.frameCount, 2)
        }
    }

    func testDownsampledGIFAPNGAndWebPPaintTheOverlayAndKeepTheUnchangedHalf() async throws {
        let bounds = NSRect(x: 0, y: 0, width: 80, height: 40)
        let window = NSWindow(contentRect: bounds, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let raster = NativeInlineImageRaster(frame: bounds)
        window.contentView = raster
        defer { raster.setThumbnail(nil, playing: false); window.contentView = nil; window.close() }

        func paintedColor(at fraction: CGFloat) throws -> NSColor {
            let bitmap = try XCTUnwrap(raster.bitmapImageRepForCachingDisplay(in: raster.bounds))
            raster.cacheDisplay(in: raster.bounds, to: bitmap)
            let x = Int(CGFloat(bitmap.pixelsWide) * fraction)
            return try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }

        for format in ["gif", "apng", "webp"] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "WideOverlay", withExtension: format, subdirectory: "Fixtures"))
            let image = try XCTUnwrap(NativeInlineImagePreview.decode(Data(contentsOf: url)))
            XCTAssertEqual(image.size, NSSize(width: 640, height: 320), format)
            raster.setThumbnail(image, playing: false)
            XCTAssertGreaterThan(try paintedColor(at: 0.75).greenComponent, 0.8, format)
            raster.setThumbnail(image, playing: true)
            for _ in 0..<100 {
                if try paintedColor(at: 0.75).blueComponent > 0.8 { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            raster.setThumbnail(image, playing: false)
            XCTAssertGreaterThan(try paintedColor(at: 0.75).blueComponent, 0.8, format)
            XCTAssertGreaterThan(try paintedColor(at: 0.25).greenComponent, 0.8, format)
        }
    }

    func testMediumImageAboveTwoMiBRetainsAnimation() throws {
        var data = try NativeSyntheticAnimatedImage.gif(width: 8, height: 8)
        // Valid GIF comment subblocks between the final frame and the trailer.
        let block = [UInt8(255)] + Array(repeating: UInt8(65), count: 255)
        var comment = Data([0x21, 0xfe])
        for _ in 0..<8192 { comment.append(contentsOf: block) }
        comment.append(0)
        data.insert(contentsOf: comment, at: data.count - 1)
        let thumbnail = try XCTUnwrap(NativeInlineImagePreview.decode(data))
        XCTAssertEqual(NativeInlineImagePreview.frameCount(thumbnail), 2)
    }

    func testOversizedLogicalCanvasNeverRetainsAnInlineAnimation() throws {
        var data = try NativeSyntheticAnimatedImage.gif(frames:2,width:1,height:1)
        data.replaceSubrange(6..<10,with:[UInt8(0x01),0x10,0x01,0x10])
        // A hand-edited logical canvas may be rejected by ImageIO entirely.
        // If it can be decoded, it must still use the bounded static fallback.
        if let image = NativeInlineImagePreview.decode(data) {
            XCTAssertEqual(NativeInlineImagePreview.frameCount(image),1)
            XCTAssertLessThanOrEqual(max(image.size.width,image.size.height),640)
        }
    }

    func testEncodedBudgetFallsBackWithoutDiscardingTheThumbnail() throws {
        var data = try NativeSyntheticAnimatedImage.gif(width:2,height:2)
        data.append(Data(repeating:0,count:NativeInlineImagePreview.maximumEncodedBytes))
        let image = try XCTUnwrap(NativeInlineImagePreview.decode(data))
        XCTAssertEqual(NativeInlineImagePreview.frameCount(image),1)
        XCTAssertNil(NativeInlineImagePreview.decode(Data("invalid image".utf8)))
    }

    func testOrientedAnimationShowsBothMirroredPortraitFramesAtSourceResolution() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "MirroredPortrait", withExtension: "apng", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let gallery = try XCTUnwrap(NativeViewerImage.decodeForDisplay(data, original: true))
        XCTAssertEqual(gallery.frameCount, 2)
        XCTAssertFalse(gallery.isFallbackPreview)
        for image in [try XCTUnwrap(NativeInlineImagePreview.decode(data)), gallery.image] {
            XCTAssertEqual(image.size, NSSize(width: 24, height: 48))
            let playback = try XCTUnwrap(image.playbackFrames)
            XCTAssertEqual(playback.loopCount, 2)
            XCTAssertEqual(playback.frames.count, 2)
            for (index, frame) in playback.frames.enumerated() {
                XCTAssertEqual(frame.image.size, image.size)
                XCTAssertEqual(frame.duration, Double(index + 1) / 10, accuracy: 0.001)
                let cg = try XCTUnwrap(frame.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                let bitmap = NSBitmapImageRep(cgImage: cg)
                let original = NSBitmapImageRep(cgImage: try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil)))
                for x in [3, 20] {
                    for y in [4, 43] {
                        let corner = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        // EXIF 7 reflects across the anti-diagonal of the stored raster.
                        let expected = try XCTUnwrap(original.colorAt(x: 47 - y, y: 23 - x)?.usingColorSpace(.sRGB))
                        XCTAssertEqual(corner.redComponent, expected.redComponent, accuracy: 0.01)
                        XCTAssertEqual(corner.greenComponent, expected.greenComponent, accuracy: 0.01)
                        XCTAssertEqual(corner.blueComponent, expected.blueComponent, accuracy: 0.01)
                    }
                }
            }
        }
    }

    func testAnimatedPNGPrefetchesFramesAtTheSeparateTimelineAndGalleryThresholds() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource:"GalleryMotion",withExtension:"apng",subdirectory:"Fixtures"))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL,nil))
        for count in [61,241] {
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data,"public.png" as CFString,count,nil))
            for index in 0..<count {
                CGImageDestinationAddImageFromSource(destination,source,index % 2,nil)
            }
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let inline = try XCTUnwrap(NativeInlineImagePreview.decode(data as Data))
            XCTAssertEqual(NativeInlineImagePreview.frameCount(inline), count)
            XCTAssertEqual(inline.playbackFrames?.frames.count, 1)
            let gallery = try XCTUnwrap(NativeViewerImage.decodeForDisplay(data as Data,original:true))
            XCTAssertEqual(gallery.frameCount, count)
            XCTAssertFalse(gallery.isFallbackPreview)
            XCTAssertEqual(gallery.image.playbackFrames?.frames.count, count == 61 ? count : 1)
        }
    }

    func testFiniteGIFUsesAppKitTimingForShortDelays() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource:"GalleryMotion",withExtension:"gif",subdirectory:"Fixtures"))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL,nil))
        let bytes = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(bytes,"com.compuserve.gif" as CFString,2,nil))
        CGImageDestinationSetProperties(writer,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFLoopCount:1]] as CFDictionary)
        for (index,delay) in [0.01,0.2].enumerated() {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source,index,nil))
            CGImageDestinationAddImage(writer,frame,[kCGImagePropertyGIFDictionary:[kCGImagePropertyGIFDelayTime:delay]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let image = try XCTUnwrap(NativeInlineImagePreview.decode(bytes as Data))
        let frames = try XCTUnwrap(image.playbackFrames?.frames)
        XCTAssertEqual(frames.count,2)
        XCTAssertEqual(frames[0].duration,0.1,accuracy:0.001)
        XCTAssertEqual(frames[1].duration,0.2,accuracy:0.001)
    }

    func testInlineRasterDoesNotConsumeTheContainingImageButtonsClicks() {
        let image = NativeInlineImageRaster(frame:NSRect(x:0,y:0,width:100,height:100))
        XCTAssertNil(image.hitTest(NSPoint(x:50,y:50)))
    }
}
