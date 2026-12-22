import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeTextDocumentLayoutTests:XCTestCase {
    func testReenablingWrapShrinksExpandedDocumentAndReturnsToStartOfLine() {
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:480,height:320))
        scroll.hasVerticalScroller = true
        let view = NSTextView(frame:scroll.contentView.bounds)
        view.font = .monospacedSystemFont(ofSize:13,weight:.regular)
        view.textContainerInset = NSSize(width:20,height:20)
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        view.string = String(repeating:"Long synthetic line ",count:80)
        scroll.documentView = view
        NativeTextDocumentView.updateLayout(of:scroll,wrap:true)
        let wrappedWidth = view.frame.width
        NativeTextDocumentView.updateLayout(of:scroll,wrap:false)
        XCTAssertGreaterThan(view.frame.width,wrappedWidth*2)
        scroll.contentView.scroll(to:NSPoint(x:500,y:0))
        XCTAssertGreaterThan(scroll.contentView.bounds.minX,0)
        NativeTextDocumentView.updateLayout(of:scroll,wrap:true)
        XCTAssertEqual(view.frame.width,scroll.contentSize.width,accuracy:1)
        XCTAssertEqual(scroll.contentView.bounds.minX,0,accuracy:0.1)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertTrue(view.textContainer?.widthTracksTextView == true)
        view.layoutManager?.ensureLayout(for:view.textContainer!)
        let used = view.layoutManager!.usedRect(for:view.textContainer!)
        XCTAssertLessThanOrEqual(used.width,scroll.contentSize.width)
        XCTAssertGreaterThan(used.height,view.font!.pointSize*2)
        XCTAssertEqual(view.string,String(repeating:"Long synthetic line ",count:80))
    }
    func testChangingWrapKeepsTheLineBeingReadAndItsSelection() throws {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 320))
        scroll.hasVerticalScroller = true
        let view = NSTextView(frame: scroll.contentView.bounds)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textContainerInset = NSSize(width: 20, height: 20)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.string = (1...150).map { "Note \($0)  " + String(repeating: "café 😀   ", count: 24) }.joined(separator: "\r\n")
        scroll.documentView = view
        NativeTextDocumentView.updateLayout(of: scroll, wrap: true)
        let layout = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
        let marker = (view.string as NSString).range(of: "Note 61 ")
        XCTAssertNotEqual(marker.location, NSNotFound)
        func markerY() -> CGFloat {
            let glyph = layout.glyphIndexForCharacter(at: marker.location)
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + view.textContainerOrigin.y
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: markerY() + 3))
        view.setSelectedRange(marker)
        for wrap in [false, true] {
            NativeTextDocumentView.updateLayout(of: scroll, wrap: wrap)
            layout.ensureLayout(for: container)
            XCTAssertEqual(scroll.documentVisibleRect.minY, markerY() + 3, accuracy: 1, "wrap = \(wrap)")
            XCTAssertEqual(view.selectedRange(), marker)
        }

        // Read from a continuation in the middle of this long line.
        let interior = layout.glyphIndexForCharacter(at: marker.location + 120)
        let fragment = layout.lineFragmentRect(forGlyphAt: interior, effectiveRange: nil)
        let y = fragment.minY + view.textContainerOrigin.y + 3
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        NativeTextDocumentView.updateLayout(of: scroll, wrap: false)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minX, 0)
        let target = layout.boundingRect(forGlyphRange: NSRange(location: interior, length: 1), in: container)
            .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        XCTAssertTrue(scroll.documentVisibleRect.intersects(target))
        NativeTextDocumentView.updateLayout(of: scroll, wrap: true)
        XCTAssertEqual(scroll.documentVisibleRect.minY, y, accuracy: 1)
        XCTAssertEqual(view.selectedRange(), marker)
    }

    func testResizingReadOnlyTextAndCodeKeepsThePassageThroughAChangeOfDirection() async throws {
        let text = (1...130).map { "Entry \($0): " + String(repeating: "café 😀  ", count: 42) }.joined(separator: "\r\n")
        for code in [false, true] {
            let reader = code
                ? AnyView(NativeCodeEditor(text: .constant(text), filename: "log.txt", editable: false, wrap: true, label: "Code"))
                : AnyView(NativeTextDocumentView(text: text, wrap: true, findRequest: 0))
            let host = NSHostingView(rootView: reader)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 360),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            func settle() async throws {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(45))
                host.layoutSubtreeIfNeeded()
            }
            func textView(in parent: NSView) -> NSTextView? {
                if let view = parent as? NSTextView { return view }
                return parent.subviews.lazy.compactMap(textView).first
            }
            try await settle()
            let view = try XCTUnwrap(textView(in: host))
            let layout = try XCTUnwrap(view.layoutManager), container = try XCTUnwrap(view.textContainer)
            let scroll = try XCTUnwrap(view.enclosingScrollView)
            let selected = (text as NSString).range(of: "Entry 30:")
            view.setSelectedRange(selected)
            let insideLine = (text as NSString).range(of: "Entry 72:").location + 240
            func top(of glyph: Int) -> CGFloat {
                layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + view.textContainerOrigin.y
            }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: top(of: layout.glyphIndexForCharacter(at: insideLine)) + 2))
            let sample = NSPoint(x: container.lineFragmentPadding + 0.5, y: scroll.documentVisibleRect.minY - view.textContainerOrigin.y)
            let character = layout.characterIndexForGlyph(at: layout.glyphIndex(for: sample, in: container))

            scroll.viewWillStartLiveResize()
            for width in [780, 680, 735, 920, 850] {
                window.setContentSize(NSSize(width: width, height: 360))
                try await settle()
                if code, width == 680 {
                    let coordinator = try XCTUnwrap(view.delegate as? NativeCodeEditor.Coordinator)
                    coordinator.style()
                    await coordinator.task?.value
                    try await settle()
                }
                XCTAssertEqual(scroll.documentVisibleRect.minY, top(of: layout.glyphIndexForCharacter(at: character)) + 2,
                               accuracy: 1, "Code: \(code), width: \(width)")
                XCTAssertEqual(view.selectedRange(), selected)
            }
            scroll.viewDidEndLiveResize()
        }
    }

}
