import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeDialogStyleTests: XCTestCase {
    private func size<V: View>(_ view: V) -> CGSize {
        let host = NSHostingView(rootView: view.fixedSize())
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    func testSheetsGiveUnstyledButtonsTheSharedStyle() {
        let shared = size(Button("Done") {}.buttonStyle(NativeDialogButtonStyle()))
        XCTAssertEqual(size(Button("Done") {}.nativeChatAppearance()), shared)
        XCTAssertGreaterThanOrEqual(shared.height, 28)
    }

    func testSheetsGiveUnstyledFieldsTheSharedStyle() {
        let shared = size(TextField("Name", text: .constant("")).textFieldStyle(.nativeDialog).frame(width: 200))
        XCTAssertEqual(size(TextField("Name", text: .constant("")).frame(width: 200).nativeChatAppearance()), shared)
        let plain = size(TextField("Name", text: .constant("")).textFieldStyle(.plain).frame(width: 200))
        XCTAssertEqual(size(TextField("Name", text: .constant("")).textFieldStyle(.plain).frame(width: 200).nativeChatAppearance()), plain)
        XCTAssertNotEqual(shared, plain)
    }

    func testButtonsThatNameAStyleKeepIt() {
        let own = size(Button("Create channel") {}.buttonStyle(NativeSendButtonStyle()))
        XCTAssertEqual(size(Button("Create channel") {}.buttonStyle(NativeSendButtonStyle()).nativeChatAppearance()), own)
        XCTAssertNotEqual(size(Button("Create channel") {}.nativeChatAppearance()), own)
    }

    func testDialogFieldEditsItsTextAndMatchesButtonHeight() throws {
        var text = "before"
        let field = TextField("Find a person", text: Binding(get: { text }, set: { text = $0 })).textFieldStyle(.nativeDialog).frame(width: 200)
        let host = NSHostingView(rootView: field)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil; window.close() }
        XCTAssertEqual(host.fittingSize.height, 28, accuracy: 1)
        func find(_ view: NSView) -> NSTextField? { (view as? NSTextField) ?? view.subviews.lazy.compactMap(find).first }
        let native = try XCTUnwrap(find(host))
        XCTAssertFalse(native.isBezeled)
        XCTAssertTrue(window.makeFirstResponder(native))
        let editor = try XCTUnwrap(native.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("after", replacementRange: editor.selectedRange())
        XCTAssertEqual(text, "after")
    }

    /// Set NATIVE_EVIDENCE to a folder to keep the pictures.
    func testSheetsShareOneLook() async throws {
        let server = SessionTestServer()
        server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]), SessionTestServer.channel(23)]
        let names = ["wallpaperflare.com_a_very_long_wallpaper_name_from_the_web.jpg", "cutout.png"]
        server.answers["SYNO.Chat.Post.search"] = { fields in
            guard fields["limit"] != "1" else { return nil }
            let rows = names.enumerated().map { index, name in
                SessionTestServer.post(index + 1, in: 23, replies: 0).merging([
                    "type": "file", "message": "", "is_star": true, "star_at": 1_798_000_000_000 - index,
                    "create_at": 1_798_000_000_000 - index * 60_000, "file_props": ["name": name, "size": 100, "type": "file"]
                ]) { _, new in new }
            }
            return ["search_results": rows, "related_posts": [Any](), "total": rows.count]
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        _ = try await renderEvidence(NativeConversationLibrary(model: model, channelID: 23, close: {}), name: "files", width: 340, height: 520)
        _ = try await renderEvidence(NativeMessageCollection(model: model), name: "saved", width: 740, height: 560)
        _ = try await renderEvidence(NativeCreateChannelView(model: model), name: "new-channel", width: 540, height: 620)
        _ = try await renderEvidence(NativeNewConversationView(model: model), name: "new-conversation", width: 540, height: 640)
        _ = try await renderEvidence(NativeFormattingGuide(), name: "guide", width: 560, height: 520)
    }

    func testNoSystemStylesRemainInSource() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/SynologyChatNative")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for style in [".textFieldStyle(.roundedBorder)", ".buttonStyle(.link)", ".buttonStyle(.borderedProminent)"] {
                XCTAssertFalse(source.contains(style), file.lastPathComponent + " uses " + style)
            }
        }
    }
}
