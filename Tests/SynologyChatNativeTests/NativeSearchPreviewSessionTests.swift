import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeSearchPreviewSessionTests:XCTestCase {
    func testSearchExcerptOffersExpansionForTwoLineCaptionButKeepsTwoLineMessageVisible() async throws {
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession()
        defer { session.cleanup() }
        for type in ["normal", "file"] {
            let fields: [String: Any] = ["post_id": 100, "channel_id": 24, "creator_id": 10,
                                         "type": type, "message": "First line\nSecond line", "create_at": 1000]
            let post = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
            var expanded = false
            let host = NSHostingView(rootView: NativeMessageText(post: post, model: session.model,
                expandExcerpt: { expanded = true }).environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = host
            window.orderBack(nil)
            defer { window.contentView = nil; window.close() }
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            var stack: [AnyObject] = [host], visited = Set<ObjectIdentifier>()
            var more: AnyObject?
            while let item = stack.popLast() {
                guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityLabel?() == "Show more" || item.accessibilityTitle?() == "Show more" {
                    more = item
                    break
                }
                stack += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            if type == "file" {
                XCTAssertTrue(more?.accessibilityPerformPress?() == true)
                XCTAssertTrue(expanded)
            } else { XCTAssertNil(more) }
        }
    }

    func testSavedAndPinnedFileCaptionsExpandInTheirCollection() async throws {
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession(savedImageCaption: "First line\nSecond line")
        defer { session.cleanup() }
        for channelID in [nil, Int64(24)] {
            let model = session.model
            let draft = model.draft
            let host = NSHostingView(rootView: NativeMessageCollection(model: model, channelID: channelID)
                .environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 650),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = host
            window.orderBack(nil)
            defer { window.contentView = nil; window.close() }

            func moreButton() -> NSButton? {
                var stack: [AnyObject] = [host], seen = Set<ObjectIdentifier>()
                while let item = stack.popLast() {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    if let button = item as? NSButton, button.accessibilityLabel() == "Show more" { return button }
                    stack += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                return nil
            }
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if moreButton() != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let button = try XCTUnwrap(moreButton())
            XCTAssertTrue(button.accessibilityPerformPress())
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if moreButton() == nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(moreButton())
            XCTAssertNil(model.threadRoot)
            XCTAssertEqual(model.draft, draft)
            XCTAssertEqual(model.selection, 23)
        }
    }

    func testResultHashtagUsesSelectedConversationAndRechecksAccessOnActivation() async throws {
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession()
        defer { session.cleanup() }
        let model = session.model
        let post = try XCTUnwrap(session.documents.first)
        XCTAssertEqual(post.channel_id, 24)
        XCTAssertEqual(model.selection, 23)
        let link = NativeInlineLink(label: "#sample", destination: try XCTUnwrap(ChatHashtags.destination("sample")))
        var opened: [NativeHashtagDestination] = []

        func content(_ requested: NativeInlineLink?) -> NativeMessageText {
            NativeMessageText(post: post, model: model, requestedLink: .constant(requested),
                              hashtagAction: .summary(open: { opened.append($0) }))
        }
        let host = NSHostingView(rootView: content(nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func present(_ requested: NativeInlineLink?) async throws {
            host.rootView = content(requested)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        try await present(nil)
        try await present(link)
        let expected = [NativeHashtagDestination(name: "sample", channelID: 23)]
        XCTAssertEqual(opened, expected)

        try await present(nil)
        model.selection = nil
        try await present(link)
        XCTAssertEqual(opened, expected)

        try await present(nil)
        model.selection = 23
        model.channels.removeAll { $0.id == post.channel_id }
        try await present(link)
        XCTAssertEqual(opened, expected)
    }

    func testOpeningHashtagKeepsResultsVisibleUntilEditingResumes() async throws {
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession()
        defer { session.cleanup() }
        let search = NativeMessageSearchView(model: session.model, hashtag: "proposal", fixedChannelID: 24)
        let host = NSHostingView(rootView: search.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func scrollAreaFrames() -> [NSRect] {
            var frames: [NSRect] = []
            var pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast() {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityRole?() == .scrollArea, let frame = item.accessibilityFrame?() {
                    frames.append(frame)
                }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return frames
        }
        func hasLoadedPhoto(_ view: NSView) -> Bool {
            if let photo = view as? NativeInlineImageRaster, photo.image != nil { return true }
            return view.subviews.contains(where: hasLoadedPhoto)
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Search window did not reach its expected state")
        }

        try await waitUntil { hasLoadedPhoto(host) && window.firstResponder is NSTextView }
        XCTAssertEqual(scrollAreaFrames().count, 1, "Only the results should occupy the submitted search window")
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("has:", replacementRange: editor.selectedRange())
        try await waitUntil { scrollAreaFrames().count == 2 }
        let containsMenu = try XCTUnwrap(scrollAreaFrames().max(by: { $0.maxY < $1.maxY }))
        editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await waitUntil {
            let frames = scrollAreaFrames()
            guard frames.count == 2, let operatorMenu = frames.max(by: { $0.maxY < $1.maxY }) else { return false }
            return operatorMenu.height > containsMenu.height
        }
        let field = try XCTUnwrap(editor.delegate as? NSSearchField)
        editor.insertText("overview has:fi", replacementRange: editor.selectedRange())
        XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:))), true)
        try await waitUntil { scrollAreaFrames().count == 2 && !hasLoadedPhoto(host) }
        XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        try await waitUntil { hasLoadedPhoto(host) }
        XCTAssertEqual(editor.string, "overview has:file ")
        XCTAssertEqual(scrollAreaFrames().count, 1)
    }

    func testSidebarCheckerMovesUnreadRowsAndRetainsSelectedAnchorAndDraftWithoutAuthentication() async throws {
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession();defer { session.cleanup() }
        let model = session.model,original = model.draft
        _ = try await model.loadSidebarSettings()
        XCTAssertNil(model.userID)
        try session.setSidebarUnreadForChecks(1)
        XCTAssertEqual(model.sidebarSections(query:"").first?.group,.unread)
        XCTAssertEqual(model.sidebarSections(query:"").first?.channels.map(\.id),[24])
        model.selection = 24
        try session.setSidebarUnreadForChecks(0)
        XCTAssertEqual(model.sidebarSections(query:"").first?.group,.unread)
        model.selection = 23
        XCTAssertEqual(model.draft,original)
        XCTAssertFalse(model.sidebarSections(query:"").contains { $0.group == .unread })
        XCTAssertFalse(NativeChatAppConfiguration.automaticallyRestoresSavedSession(bundleID:NativeSearchPreviewChecks.sidebarBundleID))
    }
    func testInteractiveFixtureLoadsAllTypesWithoutAWindowOrChangingSelectedDraft() async throws {
        let visibleWindows = NSApplication.shared.windows.filter(\.isVisible).count
        let session = try await NativeSearchResultsUIFixture.makeInteractiveSession();defer { session.cleanup() }
        let model = session.model,original = model.draft,owner = UUID();var textBytes = Data()
        XCTAssertEqual(NSApplication.shared.windows.filter(\.isVisible).count,visibleWindows)
        XCTAssertEqual(session.documents.count,4);XCTAssertEqual(model.selection,23);XCTAssertNil(model.userID)
        for (index,post) in session.documents.enumerated() {
            model.openSearchDocument(post,owner:owner);await model.documentPreviewTask?.value
            XCTAssertNil(model.documentPreviewError);XCTAssertEqual(model.selection,23);XCTAssertEqual(model.draft,original)
            switch (index,model.documentPreviewContent) {
            case (0,.text(let text)):XCTAssertTrue(text.contains("No sign-in or real NAS data"));textBytes = Data(text.utf8)
            case (1,.pdf(let pdf)):XCTAssertEqual(pdf.pageCount,2)
            case (2,.media(let media)),(3,.media(let media)):XCTAssertEqual(media.player.rate,0);XCTAssertNil(media.file)
            default:XCTFail("Synthetic preview type did not load")
            }
            model.closeDocumentPreview()
        }
        let destination = session.sourceDirectory.appendingPathComponent("saved-synthetic.txt");var opened:[URL] = []
        await model.saveAttachment(session.documents[0],chooseDestination:{ _ in destination },openAfterSaving:{ opened.append($0);return true },confirmOpening:{ _ in .open })
        XCTAssertEqual(try Data(contentsOf:destination),textBytes);XCTAssertEqual(opened,[destination]);XCTAssertEqual(model.downloadHistory.first?.state,.saved)
        XCTAssertEqual(NSApplication.shared.windows.filter(\.isVisible).count,visibleWindows)
        let directory = session.sourceDirectory;XCTAssertTrue(FileManager.default.fileExists(atPath:directory.path));session.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.path));XCTAssertFalse(model.connected);XCTAssertNil(model.searchDocumentOwner)
    }
}
