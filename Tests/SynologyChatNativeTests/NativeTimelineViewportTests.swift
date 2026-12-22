import AppKit
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeTimelineViewportTests:XCTestCase {
    private final class Document:NSView { override var isFlipped:Bool { true } }
    private func tick() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
    private func host(token:UUID,changed:@escaping(Int64,Bool)->Void)->(NSWindow,NSScrollView,NativeTimelineViewport.Observer,[NativeTimelineRowMarker.Marker]) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:320,height:240),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:320,height:240))
        let document = Document(frame:NSRect(x:0,y:0,width:320,height:800))
        window.contentView = scroll;scroll.documentView = document
        let markers = (0..<10).map { index in
            let marker = NativeTimelineRowMarker.Marker(frame:NSRect(x:0,y:index*80,width:320,height:80))
            marker.postID = Int64(100+index);marker.token = token;document.addSubview(marker);return marker
        }
        let observer = NativeTimelineViewport.Observer(frame:document.bounds)
        observer.configure(token:token,changed:changed);document.addSubview(observer)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible)
        addTeardownBlock { @MainActor in observer.removeFromSuperview();window.contentView = nil;window.close() }
        return (window,scroll,observer,markers)
    }
    func testHistoryRefreshPreservesASurvivingVisibleMarkerWhenTheCentreMessageDisappears() async throws {
        let token = UUID(), revision = UUID()
        let (_, scroll, observer, markers) = host(token: token) { _, _ in }
        func configure(_ ids: [Int64]) {
            observer.configure(token: token, navigation: .init(revision: revision, target: nil, alignment: .center,
                isCurrent: { true }, lastPostID: ids.last, firstPostID: ids.first,
                contains: { ids.contains($0) }, postCount: ids.count, jump: { _, _ in })) { _, _ in }
        }
        configure(markers.map(\.postID))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 270))
        await tick(); await tick()
        let survivor = markers[5]
        let before = survivor.frame.minY - scroll.documentVisibleRect.minY
        let keep = markers.filter { ![100, 101, 104].contains($0.postID) }
        configure(keep.map(\.postID))
        for marker in markers where !keep.contains(marker) { marker.removeFromSuperview() }
        for (index, marker) in keep.enumerated() { marker.setFrameOrigin(NSPoint(x: 0, y: index * 80)) }
        scroll.documentView?.setFrameSize(NSSize(width: 320, height: keep.count * 80))
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(survivor.frame.minY - scroll.documentVisibleRect.minY, before, accuracy: 1)
    }

    func testHistoryRefreshMovesToNextKnownRowWhenEveryVisibleMessageDisappears() async throws {
        let token = UUID(), revision = UUID()
        let (_, scroll, observer, markers) = host(token: token) { _, _ in }
        func configure(_ rows: [NativeTimelineRowMarker.Marker]) {
            let ids = rows.map(\.postID)
            observer.configure(token: token, navigation: .init(revision: revision, target: nil, alignment: .center,
                isCurrent: { true }, lastPostID: ids.last, firstPostID: ids.first,
                contains: { ids.contains($0) }, postCount: ids.count, jump: { _, _ in })) { _, _ in }
        }
        configure(markers)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 270))
        await tick(); await tick()
        let keep = markers.filter { !(102...106).contains($0.postID) }
        configure(keep)
        for marker in markers where !keep.contains(marker) { marker.removeFromSuperview() }
        for (index, marker) in keep.enumerated() { marker.setFrameOrigin(NSPoint(x: 0, y: index * 80)) }
        // Leave space after the last marker so clipping alone cannot align row 107.
        scroll.documentView?.setFrameSize(NSSize(width: 320, height: keep.count * 80 + 160))
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(markers[7].frame.minY, scroll.documentVisibleRect.minY, accuracy: 1)
    }

    func testActualViewportReportsFirstVisiblePostAndBottomAfterScrolling() async {
        var reports:[(Int64,Bool)] = []
        let (window,scroll,_,_) = host(token:UUID()) { reports.append(($0,$1)) }
        await tick();await tick()
        XCTAssertEqual(reports.last?.0,100);XCTAssertEqual(reports.last?.1,false)
        scroll.contentView.scroll(to:NSPoint(x:0,y:238));scroll.reflectScrolledClipView(scroll.contentView)
        await tick();await tick()
        XCTAssertEqual(reports.last?.0,103,"A two-point tail of the previous row must not become the reading anchor")
        scroll.contentView.scroll(to:NSPoint(x:0,y:240));scroll.reflectScrolledClipView(scroll.contentView)
        await tick();await tick()
        XCTAssertEqual(reports.last?.0,103);XCTAssertEqual(reports.last?.1,false)
        scroll.contentView.scroll(to:NSPoint(x:0,y:560));scroll.reflectScrolledClipView(scroll.contentView)
        await tick();await tick()
        XCTAssertEqual(reports.last?.0,107);XCTAssertEqual(reports.last?.1,true)
        XCTAssertFalse(window.isVisible)
    }
    func testMeasuredJumpYieldsToLiveScrollAndIgnoresSupersededRequest() async throws {
        let token = UUID()
        let (_, scroll, observer, _) = host(token: token) { _, _ in }
        await tick()
        func request(_ id: Int64) {
            observer.configure(token: token, navigation: .init(revision: UUID(), target: id, alignment: .center,
                isCurrent: { true }, jump: { _, _ in XCTFail("All fixture rows are mounted") })) { _, _ in }
        }
        request(107)
        request(105)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.midY, 440, accuracy: 1)

        request(109)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 80))
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 80, accuracy: 1)
    }

    func testResizePreservesPointInsideReadingRowAfterReflow() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, jump: { _, _ in XCTFail("Reading row is mounted") })) { _, _ in }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 170))
        await tick(); await tick()
        let row = markers[3]
        let fraction = (scroll.documentVisibleRect.midY - row.frame.minY) / row.frame.height
        window.setContentSize(NSSize(width: 300, height: 210))
        row.frame = NSRect(x: 0, y: 330, width: 300, height: 160)
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.midY, row.frame.minY + fraction * row.frame.height, accuracy: 1)
    }

    func testUnbracketedScrollLeavesReadingPositionAvailableForNextResize() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, jump: { _, _ in XCTFail("The reading row is mounted") })) { _, _ in }
        await tick()
        let row = markers[4]
        scroll.contentView.scroll(to: NSPoint(x: 0, y: row.frame.midY - scroll.documentVisibleRect.height / 2))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        await tick(); await tick()
        window.setContentSize(NSSize(width: 300, height: 200))
        row.setFrameOrigin(NSPoint(x: 0, y: 530))
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.midY, row.frame.midY, accuracy: 1)
    }

    func testResizeDuringMessageJumpKeepsItsTargetInTheNewLayout() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        await tick()
        observer.configure(token: token, navigation: .init(revision: UUID(), target: 105, alignment: .center,
            isCurrent: { true }, jump: { _, _ in XCTFail("The requested row is mounted") })) { _, _ in }
        for (width, height, rowY) in [(300, 200, 460), (330, 260, 380), (310, 210, 480)] {
            window.setContentSize(NSSize(width: width, height: height))
            markers[5].setFrameOrigin(NSPoint(x: 0, y: rowY))
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(scroll.documentVisibleRect.midY, markers[5].frame.midY, accuracy: 1)
        }
    }

    func testResizeFindsUnmountedReadingRowWithoutQueueingAnotherViewIDJump() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        let row = markers[4]
        let order = markers.map(\.postID)
        var jumps = 0
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, postCount: order.count, indexOfPost: { order.firstIndex(of: $0) },
            jump: { _, _ in jumps += 1 })) { _, _ in }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: row.frame.midY - scroll.documentVisibleRect.height / 2))
        await tick(); await tick()

        window.setContentSize(NSSize(width: 300, height: 200))
        document.setFrameSize(NSSize(width: 300, height: 1600))
        for (index, marker) in markers.enumerated() {
            marker.frame = NSRect(x: 0, y: 160 * index, width: 300, height: 160)
        }
        row.isHidden = true
        // Like a lazy stack, mount the target only if its new location comes into view.
        for _ in 0..<20 {
            await tick()
            if row.frame.intersects(scroll.documentVisibleRect) { row.isHidden = false; break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(jumps, 0)
        XCTAssertFalse(row.isHidden)
        XCTAssertEqual(scroll.documentVisibleRect.midY, row.frame.midY, accuracy: 1)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1040))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 1040, accuracy: 1)
    }

    func testResizeCanFindAReadingRowOnEitherSideOfAnOversizedNeighbor() async throws {
        for neighborIndex in [3, 5] {
            let token = UUID()
            let (window, scroll, observer, markers) = host(token: token) { _, _ in }
            let document = try XCTUnwrap(scroll.documentView)
            let order = markers.map(\.postID)
            observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
                isCurrent: { true }, postCount: order.count, indexOfPost: { order.firstIndex(of: $0) },
                jump: { _, _ in XCTFail("A resize should seek synchronously") })) { _, _ in }
            let target = markers[4]
            scroll.contentView.scroll(to: NSPoint(x: 0, y: target.frame.midY - scroll.documentVisibleRect.height / 2))
            await tick(); await tick()

            // Only the neighbouring image row is mounted after the width change.
            window.setContentSize(NSSize(width: 300, height: 200))
            document.setFrameSize(NSSize(width: 300, height: 1800))
            for (index, marker) in markers.enumerated() { marker.isHidden = index != neighborIndex }
            let neighbor = markers[neighborIndex]
            neighbor.frame = NSRect(x: 0, y: 140, width: 300, height: 1000)
            target.frame = NSRect(x: 0, y: neighborIndex < 4 ? neighbor.frame.maxY : neighbor.frame.minY - 40,
                                  width: 300, height: 40)
            for _ in 0..<25 {
                if target.frame.intersects(scroll.documentVisibleRect) { target.isHidden = false; break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertFalse(target.isHidden, "The seek stayed inside neighbour \(neighborIndex)")
            XCTAssertEqual(scroll.documentVisibleRect.midY, target.frame.midY, accuracy: 1)
        }
    }

    func testFirstResizeSeekCrossesPreviouslyMeasuredAttachmentsOnEitherSide() async throws {
        for seekForward in [false, true] {
            let token = UUID()
            let (window, scroll, observer, markers) = host(token: token) { _, _ in }
            let document = try XCTUnwrap(scroll.documentView)
            let order = markers.map(\.postID)
            observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
                isCurrent: { true }, postCount: order.count, indexOfPost: { order.firstIndex(of: $0) },
                jump: { _, _ in XCTFail("Resize should move the clip synchronously") })) { _, _ in }
            // Two attachments occupy most of the distance between the reading row
            // and the only row that will still be mounted at the new width.
            let heights: [CGFloat] = [60, 60, 60, 360, 320, 80, 320, 360, 60, 60]
            var y: CGFloat = 0
            for (marker, height) in zip(markers, heights) {
                marker.frame = NSRect(x: 0, y: y, width: 320, height: height)
                y += height + 8
            }
            document.setFrameSize(NSSize(width: 320, height: y))
            let target = markers[5]
            scroll.contentView.scroll(to: NSPoint(x: 0, y: target.frame.midY - scroll.documentVisibleRect.height / 2))
            await tick(); await tick()

            window.setContentSize(NSSize(width: 300, height: 200))
            let neighbor = markers[seekForward ? 2 : 8]
            for marker in markers { marker.isHidden = marker !== neighbor }
            await tick(); await tick()
            XCTAssertGreaterThan(target.frame.intersection(scroll.documentVisibleRect).height, 20,
                                 "The first seek must expose enough of the reading row to mount it")
        }
    }

    func testResizeUsesNewlyMeasuredDocumentBeforeNextTimedRetry() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        let target = markers[4]
        let neighbor = markers[3]
        let order = markers.map(\.postID)
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, postCount: order.count, indexOfPost: { order.firstIndex(of: $0) },
            jump: { _, _ in XCTFail("Resize should use measured rows") })) { _, _ in }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: target.frame.midY - scroll.documentVisibleRect.height / 2))
        await tick(); await tick()

        window.setContentSize(NSSize(width: 300, height: 200))
        document.setFrameSize(NSSize(width: 300, height: 1800))
        for marker in markers { marker.isHidden = marker !== neighbor }
        neighbor.frame = NSRect(x: 0, y: 400, width: 300, height: 150)
        await tick(); await tick()
        let firstSeek = scroll.documentVisibleRect
        XCTAssertGreaterThan(firstSeek.midY, neighbor.frame.maxY)

        // The lazy stack revises its height and places the same neighbor under
        // the new clip. Use that measurement as soon as the layout is reported.
        neighbor.setFrameOrigin(NSPoint(x: 0, y: firstSeek.minY))
        document.setFrameSize(NSSize(width: 300, height: 2400))
        await tick(); await tick()
        XCTAssertGreaterThan(scroll.documentVisibleRect.midY, neighbor.frame.maxY)
    }

    func testDirectScrollWinsWhileResizeTargetIsStillUnmounted() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        let row = markers[4]
        let order = markers.map(\.postID)
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, postCount: order.count, indexOfPost: { order.firstIndex(of: $0) },
            jump: { _, _ in XCTFail("Resize should use the clip") })) { _, _ in }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: row.frame.midY - scroll.documentVisibleRect.height / 2))
        await tick(); await tick()
        window.setContentSize(NSSize(width: 300, height: 200))
        document.setFrameSize(NSSize(width: 300, height: 1600))
        for (index, marker) in markers.enumerated() {
            marker.frame = NSRect(x: 0, y: 160 * index, width: 300, height: 160)
        }
        row.isHidden = true
        for _ in 0..<20 {
            await tick()
            if row.frame.intersects(scroll.documentVisibleRect) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(row.frame.intersects(scroll.documentVisibleRect))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1100))
        row.isHidden = false
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 1100, accuracy: 1)
    }

    func testReadingRowStaysAnchoredWhileResizedDocumentIsStillBeingMeasured() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, jump: { _, _ in XCTFail("The reading row is mounted") })) { _, _ in }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 160))
        await tick(); await tick()
        let row = markers[3]
        XCTAssertEqual(scroll.documentVisibleRect.midY, row.frame.midY, accuracy: 1)
        window.setContentSize(NSSize(width: 300, height: 200))
        window.contentView?.layoutSubtreeIfNeeded()
        // The clip and row initially agree even as lazy row measurements change
        // the document height. The reading row receives its final frame later.
        for _ in 0..<10 {
            document.setFrameSize(NSSize(width: 300, height: document.frame.height + 12))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        row.setFrameOrigin(NSPoint(x: 0, y: row.frame.minY + 124))
        try await Task.sleep(nanoseconds: 70_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.midY, row.frame.midY, accuracy: 1)
    }

    func testDirectScrollDuringCorrectionWinsAcrossDocumentRemeasurement() async throws {
        let token = UUID()
        let (_, scroll, observer, markers) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        for remeasureFirst in [false, true] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: markers[5].frame.midY - scroll.documentVisibleRect.height / 2))
            await tick(); await tick()
            observer.configure(token: token, navigation: .init(revision: UUID(), target: 105, alignment: .center,
                isCurrent: { true }, jump: { _, _ in XCTFail("The requested row is mounted") })) { _, _ in }
            try await Task.sleep(nanoseconds: 42_000_000)
            let newSize = NSSize(width: 320, height: document.frame.height + 150)
            if remeasureFirst { document.setFrameSize(newSize) }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 40))
            scroll.reflectScrolledClipView(scroll.contentView)
            if !remeasureFirst { document.setFrameSize(newSize) }
            try await Task.sleep(nanoseconds: 110_000_000)
            XCTAssertEqual(scroll.documentVisibleRect.minY, 40, accuracy: 1)
        }
    }

    func testExplicitLatestMaterializesLastRowAndReportsActualBottom() async throws {
        let token = UUID(), revision = UUID()
        let (_, scroll, observer, markers) = host(token: token) { _, _ in }
        await tick()
        let last = markers[9]
        last.isHidden = true
        var jumps: [Int64] = []
        var bottom: Bool?
        func configure(latest: UUID) {
            observer.configure(token: token, navigation: .init(revision: revision, target: nil, alignment: .center,
                isCurrent: { true }, latestRevision: latest, lastPostID: last.postID, jump: { id, alignment in
                    guard case .latest = alignment else { return XCTFail("Expected a latest-message request") }
                    jumps.append(id)
                    last.isHidden = false
                }), bottomChanged: { bottom = $0 }) { _, _ in }
        }
        configure(latest: UUID())
        await tick()
        XCTAssertEqual(bottom, false)
        configure(latest: UUID())
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(jumps, [109])
        XCTAssertEqual(bottom, true)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, scroll.documentView!.bounds.maxY, accuracy: 1)
    }

    func testScrollToEstimatedBottomFollowsMeasurementBeforeNextReport() async throws {
        let token = UUID()
        let (_, scroll, observer, markers) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        let last = try XCTUnwrap(markers.last)
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, lastPostID: last.postID, jump: { _, _ in XCTFail("All rows are mounted") })) { _, _ in }
        await tick(); await tick()

        func scrollToBottom() {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.documentVisibleRect.height))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        func growLastRow() {
            document.setFrameSize(NSSize(width: document.frame.width, height: document.frame.height + 180))
            last.setFrameSize(NSSize(width: last.frame.width, height: last.frame.height + 180))
        }
        // AppKit can keep the wheel gesture active throughout the lazy stack's measurement.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scrollToBottom()
        growLastRow()
        await tick(); await tick()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)

        scrollToBottom()
        let reversedY = scroll.documentVisibleRect.minY - 90
        scroll.contentView.scroll(to: NSPoint(x: 0, y: reversedY))
        scroll.reflectScrolledClipView(scroll.contentView)
        growLastRow()
        await tick(); await tick()
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        XCTAssertEqual(scroll.documentVisibleRect.minY, reversedY, accuracy: 1)
    }

    func testHistoricalPageFollowsMeasurementAtItsEdgeAndStaysPutWhenNewerPostsArrive() async throws {
        let token = UUID(), revision = UUID()
        let (_, scroll, observer, _) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        func configure(end: Int64) {
            observer.configure(token: token, navigation: .init(revision: revision, target: nil, alignment: .center,
                isCurrent: { true }, contextEndPostID: end, firstPostID: 100,
                postCount: Int(end - 99), jump: { _, _ in XCTFail("Existing reading position should be retained") })) { _, _ in }
        }
        configure(end: 109)
        await tick(); await tick()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.documentVisibleRect.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        // SwiftUI can update its estimate immediately and again after the next report.
        for _ in 0..<2 {
            document.setFrameSize(NSSize(width: 320, height: document.bounds.height + 140))
            await tick(); await tick()
            XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        }
        let readingY = scroll.documentVisibleRect.minY
        configure(end: 110)
        await tick()
        document.setFrameSize(NSSize(width: 320, height: document.bounds.height + 180))
        await tick(); await tick()
        XCTAssertEqual(scroll.documentVisibleRect.minY, readingY, accuracy: 1)
    }

    func testLateReflowOfLastMessageAfterResizeRetainsBottomUntilReaderScrollsAway() async throws {
        let token = UUID()
        let (window, scroll, observer, markers) = host(token: token) { _, _ in }
        let document = try XCTUnwrap(scroll.documentView)
        let last = try XCTUnwrap(markers.last)
        observer.configure(token: token, navigation: .init(revision: UUID(), target: nil, alignment: .center,
            isCurrent: { true }, lastPostID: last.postID, jump: { _, _ in XCTFail("Last message is mounted") })) { _, _ in }
        await tick(); await tick()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.documentVisibleRect.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        await tick(); await tick()
        try await Task.sleep(nanoseconds: 80_000_000)
        window.setContentSize(NSSize(width: 320, height: 200))
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)

        func growLastMessage(by extra: CGFloat) {
            document.setFrameSize(NSSize(width: 320, height: document.frame.height + extra))
            last.setFrameSize(NSSize(width: 320, height: last.frame.height + extra))
        }
        growLastMessage(by: 180)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: 160))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(nanoseconds: 60_000_000)
        growLastMessage(by: 80)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 160, accuracy: 1)
    }

    func testLatestCanRecoverFromAnEmptyEstimatedDocumentEnd() async throws {
        let token = UUID()
        let (_, scroll, observer, markers) = host(token: token) { _, _ in }
        markers.forEach { $0.isHidden = true }
        let clip = scroll.contentView
        let bottom = scroll.documentView!.bounds.maxY - scroll.documentVisibleRect.height
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        await tick()
        let listener = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                                                               object: clip, queue: .main) { _ in
            // Model a lazy stack that can create its last row again once
            // a change in the clip brings real content back into range.
            MainActor.assumeIsolated {
                if clip.bounds.minY <= bottom - 2 * clip.bounds.height { markers[9].isHidden = false }
            }
        }
        defer { NotificationCenter.default.removeObserver(listener) }
        observer.configure(token: token, navigation: .init(revision: UUID(), target: 109, alignment: .latest,
            isCurrent: { true }, jump: { _, _ in XCTFail("There are no mounted row IDs to target") })) { _, _ in }
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertFalse(markers[9].isHidden)
        XCTAssertEqual(scroll.documentVisibleRect.minY, bottom, accuracy: 1)
        XCTAssertTrue(markers[9].frame.intersects(scroll.documentVisibleRect))
    }

    func testReplacedReaderIgnoresOldMarkersAndDetachedObserverCannotPublish() async {
        var oldReports:[Int64] = [],newReports:[Int64] = []
        let (_,scroll,observer,markers) = host(token:UUID()) { id,_ in oldReports.append(id) }
        let replacement = UUID()
        observer.configure(token:replacement) { id,_ in newReports.append(id) }
        await tick();await tick()
        XCTAssertTrue(oldReports.isEmpty);XCTAssertTrue(newReports.isEmpty)
        markers[0].token = replacement
        observer.configure(token:replacement) { id,_ in newReports.append(id) }
        await tick();await tick()
        XCTAssertEqual(newReports,[100])
        observer.removeFromSuperview()
        scroll.contentView.scroll(to:NSPoint(x:0,y:320));scroll.reflectScrolledClipView(scroll.contentView)
        await tick();await tick()
        XCTAssertEqual(newReports,[100]);XCTAssertTrue(oldReports.isEmpty)
    }
    func testRowRelayoutUpdatesAnchorWithoutScrollingOrDocumentResize() async {
        var reports:[Int64] = []
        let (_,scroll,_,markers) = host(token:UUID()) { id,_ in reports.append(id) }
        scroll.contentView.scroll(to:NSPoint(x:0,y:240))
        await tick();await tick()
        XCTAssertEqual(reports.last,103)
        // SwiftUI can settle lazy-row geometry after the scroll notification.
        markers[2].setFrameOrigin(NSPoint(x:0,y:240))
        markers[3].setFrameOrigin(NSPoint(x:0,y:320))
        await tick();await tick()
        XCTAssertEqual(reports.last,102)
    }
    func testHiddenCachedAncestorCannotBecomeVisibleReadingAnchor() async {
        var reports:[Int64] = []
        let (_,scroll,observer,markers) = host(token:UUID()) { id,_ in reports.append(id) }
        scroll.contentView.scroll(to:NSPoint(x:0,y:240));scroll.reflectScrolledClipView(scroll.contentView)
        await tick();await tick()
        XCTAssertEqual(reports.last,103)
        let document = scroll.documentView!
        let cached = NSView(frame:NSRect(x:0,y:200,width:320,height:300))
        cached.isHidden = true;document.addSubview(cached)
        let predecessor = markers[2]
        predecessor.removeFromSuperview();cached.addSubview(predecessor)
        predecessor.frame = cached.bounds
        XCTAssertFalse(predecessor.isHidden)
        XCTAssertTrue(predecessor.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(predecessor.convert(predecessor.bounds,to:document).intersection(scroll.documentVisibleRect).height,20)
        observer.configure(token:markers[3].token) { id,_ in reports.append(id) }
        await tick();await tick()
        XCTAssertEqual(reports.last,103,"An overlapping but hidden lazy-cache frame is not a visible message")
        cached.isHidden = false
        observer.configure(token:markers[3].token) { id,_ in reports.append(id) }
        await tick();await tick()
        XCTAssertEqual(reports.last,102,"A genuinely visible predecessor still participates in anchor measurement")
    }
}
