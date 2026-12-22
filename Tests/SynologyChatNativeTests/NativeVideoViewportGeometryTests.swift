#if DEBUG
import AppKit
import AVKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeVideoViewportGeometryTests:XCTestCase {
    private func videos(_ view:NSView)->[AVPlayerView] {
        (view as? AVPlayerView).map { [$0] } ?? view.subviews.flatMap(videos)
    }
    func testOpeningVideoRoutesSpaceToAVKitAndPreservesAnActiveField() async throws {
        _ = NSApplication.shared
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession()
        defer { session.cleanup() }
        let target = try XCTUnwrap(session.documents.first { $0.file_props?.name == "Research presentation.mp4" })
        session.model.openSearchDocument(target, owner: UUID())
        await session.model.documentPreviewTask?.value
        guard case .media(let playback) = session.model.documentPreviewContent else { return XCTFail("Missing video") }
        playback.player.isMuted = true

        for editing in [false, true] {
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let container = NSView(frame: window.contentLayoutRect)
            window.contentView = container
            defer { window.contentView = nil; window.close() }
            let field = NSTextField(frame: NSRect(x: 0, y: 660, width: 250, height: 24))
            container.addSubview(field)
            if editing {
                XCTAssertTrue(window.makeFirstResponder(field))
                field.currentEditor()?.string = "draft"
            }
            let host = NSHostingView(rootView: NativeDocumentPreview(model: session.model))
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 650)
            container.addSubview(host)
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            let video = try XCTUnwrap(videos(host).first)
            if editing {
                XCTAssertTrue(window.firstResponder === field.currentEditor())
                XCTAssertEqual(field.currentEditor()?.string, "draft")
                continue
            }
            let focus = try XCTUnwrap(window.firstResponder as? NSView)
            XCTAssertTrue(focus === video || focus.isDescendant(of: video))
            for expectedPlaying in [true, false] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
                window.sendEvent(event)
                for _ in 0..<20 where (playback.player.rate > 0) != expectedPlaying {
                    try await Task.sleep(for: .milliseconds(15))
                }
                XCTAssertEqual(playback.player.rate > 0, expectedPlaying)
            }
        }
    }

    func testActualDocumentVideoFitsBothSupportedSheetSizes() async throws {
        _ = NSApplication.shared
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession()
        defer { session.cleanup() }
        let target = try XCTUnwrap(session.documents.first { $0.file_props?.name == "Research presentation.mp4" })
        session.model.openSearchDocument(target,owner:UUID())
        await session.model.documentPreviewTask?.value
        XCTAssertNil(session.model.documentPreviewError)
        guard case .media(let playback) = session.model.documentPreviewContent else { return XCTFail("Generated video did not load") }
        XCTAssertEqual(playback.kind,.video);XCTAssertEqual(playback.player.rate,0)
        let host = NSHostingView(rootView:AnyView(NativeDocumentPreview(model:session.model).environment(\.nativeChatStyle,ChatAppearanceStyle.dark).environment(\.colorScheme,.dark)))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:900,height:650),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = host
        defer { host.rootView = AnyView(EmptyView());window.contentView = nil;window.close() }
        var measurements:[[String:Any]] = []
        for size in [NSSize(width:900,height:650),NSSize(width:760,height:520)] {
            window.setContentSize(size)
            for _ in 0..<16 { try await Task.sleep(nanoseconds:15_000_000);host.layoutSubtreeIfNeeded() }
            let player = try XCTUnwrap(videos(host).first)
            let rect = player.convert(player.bounds,to:host)
            measurements.append(["host":NSStringFromRect(host.bounds),"video":NSStringFromRect(rect),"controls_style":player.controlsStyle.rawValue,"window_visible":window.isVisible,"mouse_movement_events":window.acceptsMouseMovedEvents])
            XCTAssertTrue(host.bounds.insetBy(dx:-1,dy:-1).contains(rect),"Video view, including its native controls, must fit the document viewport: \(measurements.last!)")
            XCTAssertGreaterThan(rect.height,100);XCTAssertGreaterThan(rect.width,size.width-50)
            XCTAssertTrue(player.player === playback.player);XCTAssertEqual(player.controlsStyle,.inline)
            XCTAssertFalse(window.isVisible)
        }
        if let path = ProcessInfo.processInfo.environment["NATIVE_VIDEO_GEOMETRY_EVIDENCE"] {
            try JSONSerialization.data(withJSONObject:measurements,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path))
        }
    }
}
#endif
