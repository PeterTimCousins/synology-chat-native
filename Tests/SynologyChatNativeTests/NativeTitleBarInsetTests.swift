import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// The page of the main window reaches under the title bar. macOS reserves space there in every scroll view that
/// passes it, which hid the code in a message for as long as the message stayed loaded.
@MainActor final class NativeTitleBarInsetTests: XCTestCase {
    private final class Page: NSView { override var isFlipped: Bool { true } }
    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }
    private func window(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true; window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = view; window.orderBack(nil)
        return window
    }

    func testCodeThatPassedUnderTheTitleBarStaysVisible() async throws {
        let host = NSHostingView(rootView: NativeCodeEditor(text: .constant("let first = 1\nlet second = 2"), filename: "a.swift", editable: false, label: "Code",
                                                            forwardsVerticalScrollAtEdges: true).frame(width: 400, height: 66))
        host.frame = NSRect(x: 0, y: 500, width: 400, height: 66)
        let page = Page(frame: NSRect(x: 0, y: 0, width: 400, height: 1400)); page.addSubview(host)
        let outer = NativeTimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)); outer.documentView = page
        let window = window(outer)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        for y in [400, 490, 500, 520, 480, 400] as [CGFloat] {
            outer.contentView.scroll(to: NSPoint(x: 0, y: y)); outer.reflectScrolledClipView(outer.contentView)
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
            let code = try XCTUnwrap(all(NativeCodeEditor.CodeScrollView.self, in: host).first)
            XCTAssertEqual(code.contentInsets.top, 0, "at \(y)"); XCTAssertEqual(code.contentInsets.bottom, 0, "at \(y)")
            XCTAssertEqual(code.documentVisibleRect.minY, 0, "at \(y)")
            XCTAssertEqual(outer.contentInsets.top, 0)
        }
    }

    func testNoScrollViewOfTheMainWindowReservesSpaceForTheTitleBar() async throws {
        for native in [true, false] {
            let model = try await NativeTimelineChecks.makeModel(actions: false)
            defer { model.signOutLocally() }
            let base = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            let host = NSHostingView(rootView: native ? base.usingNativeMessageViewport() : base)
            host.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
            let window = window(host)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
            let owned = all(NSScrollView.self, in: host).filter { $0 is NativeTimelineScrollView || $0 is NativeTextReaderScrollView || $0 is NativeComposerText.SizingScroll }
            XCTAssertGreaterThan(owned.count, native ? 1 : 0)
            for scroll in owned { XCTAssertFalse(scroll.automaticallyAdjustsContentInsets, "\(type(of: scroll))"); XCTAssertEqual(scroll.contentInsets.top, 0, "\(type(of: scroll))") }
        }
    }
}
