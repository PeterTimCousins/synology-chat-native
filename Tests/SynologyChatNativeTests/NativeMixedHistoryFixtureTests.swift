#if DEBUG
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeMixedHistoryFixtureTests: XCTestCase {
    func testBackToLatestCanReloadAndPageAgainAfterReachingStart() async throws {
        let model = try await NativeRichHistoryChecks.makePagedModel()
        defer { model.signOutLocally() }
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1120, height: 840),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        let draft = model.draft
        for count in [60, 90, 120] {
            await model.loadOlder()
            XCTAssertEqual(model.posts.count, count)
            try await Task.sleep(nanoseconds: 60_000_000)
            host.layoutSubtreeIfNeeded()
        }
        await model.loadOlder()
        XCTAssertFalse(model.canLoadOlder)
        XCTAssertEqual(model.posts.map(\.id), Array(Int64(5001)...5120))

        model.loadSelection(returningToLatest: true)
        await model.historyTask?.value
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id), Array(Int64(5091)...5120))
        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 25_000_000)
            host.layoutSubtreeIfNeeded()
            if showsLatest(in: host) { break }
        }
        XCTAssertTrue(showsLatest(in: host), "Latest message missing after reload. " + NativeTimelineViewport.diagnostic)
        await model.loadOlder()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.posts.map(\.id), Array(Int64(5061)...5120))
        XCTAssertEqual(model.draft, draft)
    }

    func testLoadingOlderHistoryRetainsTheRowAtViewportCenter() async throws {
        let model = try await NativeRichHistoryChecks.makePagedModel()
        defer { model.signOutLocally() }
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1120, height: 840),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        model.scrollPostID = 5105
        for _ in 0..<50 {
            try await Task.sleep(nanoseconds: 20_000_000)
            host.layoutSubtreeIfNeeded()
            if centeredPost(host) == 5105 { break }
        }
        XCTAssertEqual(centeredPost(host), 5105)
        try await Task.sleep(nanoseconds: 200_000_000)
        let revision = model.historyScrollRevision
        await model.loadOlder()
        try await Task.sleep(nanoseconds: 350_000_000)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.posts.count, 60)
        XCTAssertEqual(centeredPost(host), 5105, NativeTimelineViewport.diagnostic)
        XCTAssertEqual(model.historyScrollRevision, revision)
    }

    func testGalleryIncludesOlderImagesAndDisplaysOriginalAnimatedFile() async throws {
        let model = try await NativeRichHistoryChecks.makePagedModel()
        defer { model.signOutLocally() }
        let draft = model.draft
        let gif = try XCTUnwrap(model.posts.first(where: { $0.id == 5118 }))
        model.openImage(gif)
        await model.imageHistoryTask?.value
        await model.imageViewerTask?.value
        XCTAssertNil(model.imageHistoryError)
        XCTAssertNil(model.imageViewerError)
        XCTAssertEqual(model.imageViewerPosition, 24)
        XCTAssertEqual(model.imageViewerCount, 24)
        XCTAssertEqual(model.imageViewerFrameCount, 2)
        XCTAssertTrue(model.imageViewerOriginal)
        model.moveViewerImage(by: -1)
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, 5117)
        XCTAssertNotNil(model.imageViewerImage)
        XCTAssertEqual(model.imageViewerFrameCount, 1)
        model.closeImageViewer()
        XCTAssertEqual(model.draft, draft)
    }

    func testShowImageSourcePreservesInlineEditUntilEditingEnds() async throws {
        let model = try await NativeRichHistoryChecks.makePagedModel()
        defer { model.signOutLocally() }
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1120, height: 840),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        let owner = UUID(), token = model.historyViewportToken, draft = model.draft
        let edited = try XCTUnwrap(model.posts.first(where: { $0.id == 5116 }))
        model.beginMessageEditing(owner: owner, post: edited)
        let session = try XCTUnwrap(model.messageEditorSession(owner: owner))
        model.openImage(try XCTUnwrap(model.posts.first(where: { $0.id == 5118 })))
        await model.imageHistoryTask?.value
        for _ in 0..<6 { model.moveViewerImage(by: -1) }
        await model.imageViewerTask?.value
        XCTAssertEqual(model.imageViewerPost?.id, 5088)
        XCTAssertFalse(model.posts.contains(where: { $0.id == 5088 }))

        XCTAssertFalse(model.jumpFromImageViewer())
        XCTAssertEqual(model.imageViewerPost?.id, 5088)
        XCTAssertEqual(model.messageEditorSession(owner: owner), session)
        XCTAssertEqual(model.historyViewportToken, token)
        XCTAssertEqual(model.draft, draft)

        model.endMessageEditing(owner: owner)
        XCTAssertTrue(model.jumpFromImageViewer())
        await model.historyTask?.value
        XCTAssertNil(model.imageViewerPost)
        XCTAssertNil(model.error)
        XCTAssertTrue(model.viewingMessageContext)
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 25_000_000)
            host.layoutSubtreeIfNeeded()
            if centeredPost(host) == 5088 { break }
        }
        XCTAssertEqual(centeredPost(host), 5088, NativeTimelineViewport.diagnostic)
        XCTAssertEqual(model.posts.map(\.id), Array(Int64(5073)...5103))
        XCTAssertEqual(model.draft, draft)
    }

    private func centeredPost(_ view: NSView) -> Int64? {
        guard !view.isHidden else { return nil }
        if let marker = view as? NativeTimelineRowMarker.Marker, let scroll = marker.enclosingScrollView,
           let document = scroll.documentView {
            let rect = marker.convert(marker.bounds, to: document)
            if rect.minY <= scroll.documentVisibleRect.midY && rect.maxY >= scroll.documentVisibleRect.midY { return marker.postID }
        }
        for child in view.subviews { if let id = centeredPost(child) { return id } }
        return nil
    }

    private func showsLatest(in view: NSView) -> Bool {
        guard !view.isHidden else { return false }
        if let marker = view as? NativeTimelineRowMarker.Marker, marker.postID == 5120,
           let scroll = marker.enclosingScrollView, let document = scroll.documentView {
            let visible = marker.convert(marker.bounds, to: document).intersection(scroll.documentVisibleRect)
            return visible.width > 0 && visible.height >= 20 && NativeScrollVisibility.isAtBottom(
                content: document.bounds, visible: scroll.documentVisibleRect, flipped: document.isFlipped)
        }
        return view.subviews.contains { showsLatest(in: $0) }
    }
}
#endif
