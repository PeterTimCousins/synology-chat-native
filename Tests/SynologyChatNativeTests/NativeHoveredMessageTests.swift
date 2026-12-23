import AppKit
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeHoveredMessageTests: XCTestCase {
    private typealias Row = NativeMessageHoverTracking.TrackingView
    private var hovered: Set<String> = []
    private var window: NSWindow!

    override func setUp() async throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }
    override func tearDown() async throws { Row.current?.leave(); window.close(); window = nil }

    private func row(_ name: String, y: CGFloat) -> Row {
        let row = Row(frame: NSRect(x: 0, y: y, width: 200, height: 50))
        row.pointer = { _ in NSPoint(x: 100, y: 25) }
        row.onHover = { [unowned self] in if $0 { hovered.insert(name) } else { hovered.remove(name) } }
        window.contentView!.addSubview(row)
        return row
    }
    private func settle() async { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }

    func testAMessageThatMovesAwayFromAStillPointerIsNoLongerHovered() async {
        let first = row("first", y: 0)
        first.enter(); XCTAssertEqual(hovered, ["first"])
        first.updateTrackingAreas(); await settle()
        XCTAssertEqual(hovered, ["first"], "The pointer is still over it")
        first.setFrameOrigin(NSPoint(x: 0, y: 100))
        first.updateTrackingAreas(); await settle()
        XCTAssertEqual(hovered, [])
        first.setFrameOrigin(.zero); first.enter()
        XCTAssertEqual(hovered, ["first"], "It can be hovered again")
    }
    func testOnlyOneMessageIsHovered() {
        let first = row("first", y: 0), second = row("second", y: 50)
        first.enter(); second.enter()
        XCTAssertEqual(hovered, ["second"])
        // Late news about the first message leaves the second alone.
        first.leave(); XCTAssertEqual(hovered, ["second"])
        second.leave(); XCTAssertEqual(hovered, [])
    }
    func testSwitchingToAnotherAppOrRemovingTheMessageEndsHovering() async {
        let first = row("first", y: 0)
        first.enter()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        await settle()
        XCTAssertEqual(hovered, [])
        first.enter(); XCTAssertEqual(hovered, ["first"])
        first.removeFromSuperview()
        XCTAssertEqual(hovered, [])
    }
}
