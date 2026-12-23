import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// The message, reply and edit fields grow with their text, up to about 40% of the window.
@MainActor final class NativeComposerGrowthTests: XCTestCase {
    private struct Mounted {
        let host: NSHostingView<AnyView>
        let window: NSWindow
        func all<T: NSView>(_ type: T.Type, in view: NSView? = nil) -> [T] {
            let view = view ?? host
            return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
        }
        func settle() async throws { for _ in 0..<14 { try await Task.sleep(nanoseconds: 15_000_000); host.layoutSubtreeIfNeeded() } }
        var field: NativeComposerText.SizingScroll? { all(NativeComposerText.SizingScroll.self).last }
        /// The reader is the largest scroll view that is neither the sidebar nor a text field.
        var reader: NSScrollView? {
            all(NSScrollView.self).filter { !($0 is NativeComposerText.SizingScroll) && $0.convert($0.bounds, to: host).maxX > host.bounds.maxX - 60 }
                .max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
        }
        func distanceFromBottom() throws -> CGFloat {
            let reader = try XCTUnwrap(reader)
            return try XCTUnwrap(reader.documentView).frame.height - reader.documentVisibleRect.maxY
        }
        /// SwiftUI can deliver the scroll that keeps the latest message in view a few turns after the resize.
        func settle(at distance: CGFloat) async throws {
            for _ in 0..<12 { try await settle(); if abs(try distanceFromBottom() - distance) <= 2 { return } }
        }
        func image(_ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] else { return }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
    }
    private func mount(_ view: some View, _ width: CGFloat, _ height: CGFloat) async throws -> Mounted {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        addTeardownBlock { @MainActor in host.rootView = AnyView(EmptyView()); window.contentView = nil; window.close() }
        let mounted = Mounted(host: host, window: window)
        for _ in 0..<4 { try await mounted.settle() }
        return mounted
    }
    private func model() async throws -> NativeChatPreviewModel {
        let server = SessionTestServer()
        server.posts[23] = (1...60).reversed().map { SessionTestServer.post($0, in: 23, replies: $0 == 60 ? 40 : 0) }
            + (100..<140).map { SessionTestServer.post($0, in: 23, thread: 60) }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23
        model.loadSelection()
        await model.historyTask?.value
        return model
    }
    private let short = (1...5).map { "Line \($0)" }.joined(separator: "\n")
    private let long = (1...60).map { "Line \($0)" }.joined(separator: "\n")

    func testMaximumFollowsTheWindowAndNeverFallsBelowTheMinimum() {
        XCTAssertEqual(NativeAutocompleteComposer.maximumHeight(inWindowOf: 1400, minimum: 64), 560)
        XCTAssertEqual(NativeAutocompleteComposer.maximumHeight(inWindowOf: 800, minimum: 64), 320)
        XCTAssertEqual(NativeAutocompleteComposer.maximumHeight(inWindowOf: 560, minimum: 64), 110)
        XCTAssertEqual(NativeAutocompleteComposer.maximumHeight(inWindowOf: 400, minimum: 64), 64)
        XCTAssertEqual(NativeAutocompleteComposer.maximumHeight(inWindowOf: 0, minimum: 64), 64)
    }

    func testMessageFieldGrowsToItsMaximumThenScrollsWhileTheReaderStaysAtTheBottom() async throws {
        for virtual in [false, true] {
            let model = try await model()
            let view = NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil))
            let mounted = try await mount(virtual ? AnyView(view.usingNativeMessageViewport()) : AnyView(view), 1100, 800)
            let field = try XCTUnwrap(mounted.field)
            XCTAssertEqual(field.frame.height, NativeAutocompleteComposer.messageMinimum, accuracy: 1)
            XCTAssertEqual(try mounted.distanceFromBottom(), 0, accuracy: 40, "virtual \(virtual)")
            let start = try mounted.distanceFromBottom(), readerHeight = try XCTUnwrap(mounted.reader).frame.height
            model.draft = short
            try await mounted.settle(at: start)
            XCTAssertGreaterThan(field.frame.height, 80)
            XCTAssertLessThan(field.frame.height, 200)
            XCTAssertEqual(field.contentView.bounds.minY, 0, accuracy: 1, "Nothing is hidden while it can still grow")
            XCTAssertEqual(try mounted.distanceFromBottom(), start, accuracy: 2, "virtual \(virtual)")
            model.draft = long
            try await mounted.settle(at: start)
            XCTAssertEqual(field.frame.height, 320, accuracy: 1)
            XCTAssertGreaterThan(try XCTUnwrap(field.documentView).frame.height, 600)
            XCTAssertEqual(try mounted.distanceFromBottom(), start, accuracy: 2, "virtual \(virtual)")
            try mounted.image("composer-grown-\(virtual ? "virtual" : "standard")")
            // A sent or cleared message gives the space back.
            model.draft = ""
            try await mounted.settle(at: start)
            XCTAssertEqual(field.frame.height, NativeAutocompleteComposer.messageMinimum, accuracy: 1)
            XCTAssertEqual(try XCTUnwrap(mounted.reader).frame.height, readerHeight, accuracy: 1)
            XCTAssertEqual(try mounted.distanceFromBottom(), start, accuracy: 2, "virtual \(virtual)")
        }
    }

    func testSomeoneReadingOlderMessagesStaysThereWhileTheFieldGrows() async throws {
        let model = try await model()
        let mounted = try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)), 1100, 800)
        let reader = try XCTUnwrap(mounted.reader)
        reader.contentView.scroll(to: NSPoint(x: 0, y: 700)); reader.reflectScrolledClipView(reader.contentView)
        try await mounted.settle()
        let reading = reader.documentVisibleRect.midY
        XCTAssertGreaterThan(try mounted.distanceFromBottom(), 200)
        model.draft = long
        try await mounted.settle()
        // As when the window is resized, the line in the middle of the reader stays in the middle.
        XCTAssertEqual(reader.documentVisibleRect.midY, reading, accuracy: 2)
    }

    func testReplyFieldGrowsInItsOwnWindowAndKeepsTheThreadAtTheBottom() async throws {
        let model = try await model()
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 60 }))
        XCTAssertEqual(model.replies.count, 40)
        let mounted = try await mount(NativeThreadView(appearancePreferences: .init(defaults: nil), model: model), 640, 680)
        let field = try XCTUnwrap(mounted.field)
        XCTAssertEqual(field.frame.height, NativeAutocompleteComposer.messageMinimum, accuracy: 1)
        let start = try mounted.distanceFromBottom()
        XCTAssertEqual(start, 0, accuracy: 40)
        model.replyDraft = long
        try await mounted.settle(at: start)
        XCTAssertEqual(field.frame.height, 230, accuracy: 1)
        XCTAssertEqual(try mounted.distanceFromBottom(), start, accuracy: 2)
        model.noteUnconfirmedDelivery(.init(text: long, after: 10_000, sentAt: Date()), channelID: 23, rootID: 60)
        try await mounted.settle()
        try mounted.image("reply-grown")
    }

#if DEBUG
    func testInlineEditGrowsAndKeepsTheInsertionPointInView() async throws {
        let model = try await model()
        let post = try XCTUnwrap(model.posts.first { $0.id == 30 }), owner = UUID()
        model.beginMessageEditing(owner: owner, post: post)
        let mounted = try await mount(ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: 560)
                NativeMessageRow(post: post, model: model).fixtureEditor(.init(owner: owner, text: "Short"))
                Color.clear.frame(height: 900)
            }
        }.background(Color.black).environment(\.colorScheme, .dark), 700, 800)
        let field = try XCTUnwrap(mounted.field), editor = try XCTUnwrap(field.documentView as? NativeComposerText.ComposerTextView)
        XCTAssertEqual(field.frame.height, 70, accuracy: 1)
        XCTAssertTrue(mounted.window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        for line in 1...30 {
            editor.insertText("\nLine \(line)", replacementRange: editor.selectedRange())
            try await Task.sleep(nanoseconds: 30_000_000); mounted.host.layoutSubtreeIfNeeded()
        }
        try await mounted.settle()
        XCTAssertEqual(field.frame.height, 320, accuracy: 1)
        let caret = mounted.window.convertFromScreen(editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil))
        try mounted.image("inline-edit-grown")
        XCTAssertGreaterThan(caret.height, 5, "The insertion point is not in the window")
        XCTAssertTrue(mounted.host.bounds.contains(caret), "\(caret)")
    }
#endif
}
