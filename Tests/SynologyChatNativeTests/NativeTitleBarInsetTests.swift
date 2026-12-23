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

    func testCodeThatFirstAppearsHalfHiddenByThePageIsVisible() async throws {
        for start in stride(from: 440, through: 570, by: 10) as StrideThrough<CGFloat> {
            let page = Page(frame: NSRect(x: 0, y: 0, width: 400, height: 1400))
            let outer = NativeTimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)); outer.documentView = page
            let window = window(outer)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            outer.contentView.scroll(to: NSPoint(x: 0, y: start)); outer.reflectScrolledClipView(outer.contentView)
            let host = NSHostingView(rootView: NativeCodeEditor(text: .constant("let first = 1\n"), filename: "a.swift", editable: false, label: "Code",
                                                                forwardsVerticalScrollAtEdges: true).frame(width: 400, height: 66))
            host.frame = NSRect(x: 0, y: 500, width: 400, height: 66); page.addSubview(host)
            for y in [start, 400] {
                outer.contentView.scroll(to: NSPoint(x: 0, y: y)); outer.reflectScrolledClipView(outer.contentView)
                for _ in 0..<8 { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); try await Task.sleep(nanoseconds: 10_000_000) }
                let code = try XCTUnwrap(all(NativeCodeEditor.CodeScrollView.self, in: host).first)
                XCTAssertEqual(code.documentVisibleRect.minY, 0, "started at \(start), at \(y)")
            }
        }
    }

    func testLineNumbersOfHiddenLinesAreDrawn() async throws {
        func numbers(hiddenBy start: CGFloat) async throws -> Data {
            let page = Page(frame: NSRect(x: 0, y: 0, width: 400, height: 1400))
            let outer = NativeTimelineScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)); outer.documentView = page
            let window = window(outer)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            let host = NSHostingView(rootView: NativeCodeEditor(text: .constant("1\n2\n3\n4"), filename: "a.txt", editable: false, label: "Code").frame(width: 400, height: 104))
            host.frame = NSRect(x: 0, y: 500, width: 400, height: 104); page.addSubview(host)
            outer.contentView.scroll(to: NSPoint(x: 0, y: start))
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); try await Task.sleep(nanoseconds: 10_000_000) }
            let ruler = try XCTUnwrap(all(NativeCodeEditor.CodeScrollView.self, in: host).first?.verticalRulerView)
            let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ruler.bounds.width), pixelsHigh: Int(ruler.bounds.height), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image).map { NSGraphicsContext(cgContext: $0.cgContext, flipped: true) }
            (ruler as? CodeLineRuler)?.drawHashMarksAndLabels(in: ruler.bounds)
            return try XCTUnwrap(image.tiffRepresentation)
        }
        let whole = try await numbers(hiddenBy: 450), half = try await numbers(hiddenBy: 560)
        XCTAssertEqual(whole, half)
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
