import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import SynologyChatNative

/// Things done many times a day, through the views the app itself shows.
@MainActor final class NativeEverydayActionsTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true }; override var canBecomeKey: Bool { true } }
    private var server = SessionTestServer()

    private func message(_ id: Int, _ text: String, _ more: [String: Any] = [:]) -> [String: Any] {
        SessionTestServer.post(id, in: 23).merging(["message": text, "create_at": 1_798_000_000_000 + id * 60_000]) { $1 }.merging(more) { $1 }
    }
    private func attachment(_ id: Int, _ name: String, image: Bool, _ data: Data) -> [String: Any] {
        server.files[id] = data
        return message(id, "", ["type": "file", "file_props": ["id": id, "name": name, "is_image": image, "size": data.count]])
    }
    private func model(_ posts: (NativeEverydayActionsTests) -> [[String: Any]]) async throws -> NativeChatPreviewModel {
        server = SessionTestServer()
        server.extraAPIs = ["SYNO.Chat.Post.File", "SYNO.Chat.Admin.Setting"]
        server.answers["SYNO.Chat.Admin.Setting.get"] = { _ in ["allow_edit_message": true, "allow_edit_message_time_within_min": 0] }
        server.users = [["user_id": 10, "username": "synthetic", "nickname": "Sam", "type": "human", "human_type": "dsm", "status": "online"]]
        server.channels = [SessionTestServer.channel(23, more: ["name": "design-review", "creator_id": 10])]
        server.members = [23: [10]]
        server.posts[23] = posts(self).reversed()
        for method in ["enter", "leave", "view"] { server.answers["SYNO.Chat.Channel." + method] = { _ in [:] } }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func post(_ id: Int64, _ model: NativeChatPreviewModel) throws -> ChatPost { try XCTUnwrap(model.posts.first { $0.id == id }) }
    private func settle(_ window: NSWindow, _ rounds: Int = 20) async throws {
        for _ in 0..<rounds { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
    }
    private func mount<Content: View>(_ content: Content, width: CGFloat = 1000, height: CGFloat = 700) async throws -> NSWindow {
        let window = KeyWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        window.contentView = NSHostingView(rootView: content.defaultAppStorage(ComposerTestDefaults())); window.orderBack(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil; window.close() }
        try await settle(window)
        return window
    }
    private func conversation(_ model: NativeChatPreviewModel) async throws -> NSWindow {
        try await mount(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)).usingNativeMessageViewport())
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func picture(_ type: NSBitmapImageRep.FileType = .png) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
    }

    // MARK: Dropping files

    private func dropTarget(_ model: NativeChatPreviewModel) async throws -> NSView {
        let window = try await mount(Color.clear.nativeConversationFileDrop(model: model), width: 300, height: 300)
        return try XCTUnwrap(views(NSView.self, in: window.contentView).first { !$0.registeredDraggedTypes.isEmpty })
    }
    private func drop(_ items: [NSPasteboardItem], on target: NSView) -> Bool {
        let board = NSPasteboard.withUniqueName(); addTeardownBlock { board.releaseGlobally() }
        board.writeObjects(items)
        let drag = SyntheticFileDraggingInfo(board)
        NativeConversationFileDropReader.dragPasteboard = { board }
        defer { NativeConversationFileDropReader.dragPasteboard = { NSPasteboard(name: .drag) } }
        guard target.draggingEntered(drag) == .copy, target.draggingUpdated(drag) == .copy, target.prepareForDragOperation(drag) else { return false }
        return target.performDragOperation(drag)
    }

    func testFilesDroppedOnTheConversationKeepTheirNamesAndKinds() async throws {
        let model = try await model { [$0.message(1, "Hello")] }, target = try await dropTarget(model)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("everyday-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let files = ["Holiday.png", "Notes.txt", "Report.pdf", "Figures.csv", "Unknown.qqq"].map { folder.appendingPathComponent($0) }
        for file in files { try Data("Synthetic".utf8).write(to: file) }
        // What Finder offers for every file it drags.
        let items = files.map { file in
            let item = NSPasteboardItem(); item.setString(file.absoluteString, forType: .fileURL)
            item.setData(Data([1]), forType: .init("com.apple.finder.node")); return item
        }
        XCTAssertTrue(drop(items, on: target))
        await model.composerAttachmentTask?.value
        XCTAssertNil(model.error)
        XCTAssertEqual(model.attachmentBatch?.items.map(\.displayName), files.map(\.lastPathComponent))
        XCTAssertEqual(model.attachmentBatch?.items.compactMap(\.localFile?.standardizedFileURL), files.map(\.standardizedFileURL), "The files themselves, not copies of their contents")
    }
    func testAPictureWithoutAFileCanBeDroppedButTheConversationsOwnFilesAreNotOfferedBack() async throws {
        let model = try await model { [$0.message(1, "Hello")] }, target = try await dropTarget(model)
        let own = NSPasteboardItem(); own.setData(try picture(), forType: .png); own.setData(Data(), forType: .init(NativeConversationFileDropReader.ownDragType))
        XCTAssertFalse(drop([own], on: target)); XCTAssertNil(model.composerAttachmentTask)
        let picture = NSPasteboardItem(); picture.setData(try self.picture(), forType: .png)
        XCTAssertTrue(drop([picture], on: target))
        await model.composerAttachmentTask?.value
        XCTAssertNil(model.error); XCTAssertEqual(model.attachmentBatch?.items.count, 1)
        model.dismissAttachmentBatch()
    }

    func testAPictureInTheConversationDoesNotTakeDroppedFiles() async throws {
        let picture = try picture()
        let model = try await model { [$0.attachment(1, "Holiday.png", image: true, picture)] }, window = try await conversation(model)
        XCTAssertTrue(NSImageView().registeredDraggedTypes.isEmpty == false, "What macOS does by itself")
        for view in [NativePlaybackImageView(), NativePlaybackImageView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))] {
            view.image = NSImage(data: picture); view.isEditable = false
            XCTAssertTrue(view.registeredDraggedTypes.isEmpty)
        }
        for view in views(NSImageView.self, in: window.contentView) { XCTAssertTrue(view.registeredDraggedTypes.isEmpty, "\(type(of: view))") }
    }

    // MARK: Pointing at a message

    func testAMessageOnlyTracksThePointerInsideItself() async throws {
        let model = try await model { t in (1...6).map { t.message($0, "Message \($0)") } }, window = try await conversation(model)
        let rows = views(NativeMessageHoverTracking.TrackingView.self, in: window.contentView)
        XCTAssertGreaterThan(rows.count, 3)
        for row in rows { XCTAssertTrue(row.clipsToBounds); XCTAssertTrue(row.bounds.contains(row.visibleRect), "\(row.visibleRect) in \(row.bounds)") }
    }
    func testRightClickingTheTextOfAMessageOpensItsOwnMenu() async throws {
        let model = try await model { [$0.message(1, "Morning all, the sidebar is ready")] }, window = try await conversation(model)
        let content = try XCTUnwrap(window.contentView), row = try XCTUnwrap(views(NativeVirtualTimeline.Host.self, in: content).first { $0.frame.height > 40 && !views(NativeMessageHoverTracking.TrackingView.self, in: $0).isEmpty })
        let text = try XCTUnwrap(views(NSView.self, in: row).first { $0 !== row && $0.validRequestor(forSendType: .string, returnType: nil) != nil && $0.responds(to: #selector(NSText.selectAll(_:))) })
        let point = text.convert(NSPoint(x: 20, y: text.bounds.midY), to: nil)
        func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) throws -> NSView? {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NativeVirtualTimeline.Host.clickEvent = { event }
            defer { NativeVirtualTimeline.Host.clickEvent = { NSApp.currentEvent } }
            let hit = content.hitTest(point)
            if hit === row { XCTAssertTrue(row.menu(for: event)?.items.contains { $0.title == "Reply in thread" } == true) }
            return hit
        }
        XCTAssertTrue(try click(.leftMouseDown) === text, "Text can still be selected")
        XCTAssertTrue(try click(.rightMouseDown) === row)
        XCTAssertTrue(try click(.leftMouseDown, .control) === row)
        window.makeFirstResponder(text)
        XCTAssertTrue(text.tryToPerform(#selector(NSText.selectAll(_:)), with: nil)); try await settle(window, 5)
        XCTAssertTrue(try click(.rightMouseDown) === text, "Selected text keeps the menu that copies only that part")
    }
    /// The app gets a text field from macOS where the tests get a newer view.
    func testSelectableTextIsRecognisedInEveryFormMacOSUses() async throws {
        let window = try await mount(Color.clear, width: 300, height: 100)
        let label = NSTextField(labelWithString: "Morning all"); label.isSelectable = true; label.frame = NSRect(x: 10, y: 10, width: 200, height: 20)
        window.contentView?.addSubview(label)
        typealias Host = NativeVirtualTimeline.Host
        XCTAssertTrue(Host.isTextWithoutSelection(label))
        label.selectText(nil)
        let editor = try XCTUnwrap(label.currentEditor() as? NSTextView)
        editor.selectedRange = NSRange(location: 0, length: 7)
        XCTAssertFalse(Host.isTextWithoutSelection(label)); XCTAssertFalse(Host.isTextWithoutSelection(editor))
        editor.selectedRange = NSRange(location: 3, length: 0)
        XCTAssertTrue(Host.isTextWithoutSelection(label)); XCTAssertTrue(Host.isTextWithoutSelection(editor))
        label.isSelectable = false; XCTAssertFalse(Host.isTextWithoutSelection(label))
        XCTAssertFalse(Host.isTextWithoutSelection(NSTextField(string: "Search"))); XCTAssertFalse(Host.isTextWithoutSelection(NSButton(title: "Save", target: nil, action: nil)))
        let writing = NSTextView(); XCTAssertFalse(Host.isTextWithoutSelection(writing), "A message being edited")
    }
    func testTheMenuStartsWithReplyingAndEndsWithDeleting() async throws {
        let data = try picture()
        let model = try await model { [$0.message(1, "Hello"), $0.attachment(2, "Holiday.png", image: true, data)] }, window = try await conversation(model)
        func titles(_ id: Int64) throws -> [String] {
            let marker = try XCTUnwrap(views(NativeMessageBodyOrigin.Marker.self, in: window.contentView).first { $0.postID == id }), commands = try XCTUnwrap(marker.commands?())
            return commands.keyboardMenu { commands }.items.map { $0.isSeparatorItem ? "-" : $0.title }
        }
        let text = try titles(1)
        XCTAssertEqual(Array(text.prefix(6)), ["Reply in thread", "Add reaction…", "Toggle 👍 reaction", "Copy message", "Forward message…", "Edit message"], "\(text)")
        XCTAssertEqual(Array(text.suffix(2)), ["-", "Delete message"], "\(text)")
        XCTAssertFalse(text.contains("Copy image"))
        XCTAssertEqual(Array(try titles(2).prefix(5)), ["Open image", "Copy image", "Save attachment", "-", "Reply in thread"])
    }

    // MARK: Copying and dragging out

    func testCopyingAPictureOffersTheOriginalAndAFormatEveryAppReads() async throws {
        let png = try picture(), jpeg = try picture(.jpeg)
        let model = try await model { [$0.attachment(1, "Holiday.png", image: true, png), $0.attachment(2, "Photo.jpg", image: true, jpeg),
                                       $0.attachment(3, "Broken.png", image: true, Data("nothing".utf8)), $0.attachment(4, "Notes.txt", image: false, Data("Notes".utf8))] }
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        for (id, type, data) in [(1, .png, png), (2, .init("public.jpeg"), jpeg)] as [(Int64, NSPasteboard.PasteboardType, Data)] {
            await model.copyImage(try post(id, model), to: board)
            XCTAssertEqual(board.data(forType: type), data)
            XCTAssertEqual(NSImage(pasteboard: board)?.representations.first?.pixelsWide, 40)
            XCTAssertNotNil(board.data(forType: .tiff)); XCTAssertNil(model.error)
        }
        board.clearContents(); board.setString("Kept", forType: .string)
        await model.copyImage(try post(3, model), to: board)
        XCTAssertEqual(board.string(forType: .string), "Kept"); XCTAssertEqual(model.error, "Could not copy this image. Try again.")
        XCTAssertFalse(model.canCopyImage(try post(4, model)))
    }
    func testAFileDraggedOutArrivesUnderItsNameAndIsOnlyReadThen() async throws {
        let data = Data("Synthetic notes".utf8)
        let model = try await model { [$0.attachment(1, "Notes.txt", image: false, data)] }
        let file = try XCTUnwrap(NativeFilePromise(post: try post(1, model), model: model)), delegate = try XCTUnwrap(file.delegate)
        XCTAssertEqual(delegate.filePromiseProvider(file, fileNameForType: file.fileType), "Notes.txt")
        XCTAssertTrue(file.writableTypes(for: .general).map(\.rawValue).contains(NativeConversationFileDropReader.ownDragType))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(server.calls.contains("SYNO.Chat.Post.File.get"))
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("everyday-" + UUID().uuidString + ".txt")
        addTeardownBlock { try? FileManager.default.removeItem(at: place) }
        func write() async -> Error? { await withCheckedContinuation { done in delegate.filePromiseProvider(file, writePromiseTo: place) { done.resume(returning: $0) } } }
        let failure = await write()
        XCTAssertNil(failure); XCTAssertEqual(try Data(contentsOf: place), data); XCTAssertNil(model.error)
        server.files = [:]
        let refused = await write()
        XCTAssertNotNil(refused); XCTAssertNotNil(model.error, "A file that could not be read is reported")
    }
    func testAPictureOpensWithAClickAndDragsWithAPull() async throws {
        let model = try await model { [$0.attachment(1, "Holiday.png", image: true, try! $0.picture())] }
        let view = NativeFileDragSource.Source(frame: NSRect(x: 0, y: 0, width: 100, height: 80))
        var opened = 0, asked = 0
        view.open = { opened += 1 }; view.file = { asked += 1; return nil }
        func send(_ type: NSEvent.EventType, _ x: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 40), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            switch type { case .leftMouseDown: view.mouseDown(with: event); case .leftMouseUp: view.mouseUp(with: event); default: view.mouseDragged(with: event) }
        }
        try send(.leftMouseDown, 50); try send(.leftMouseDragged, 52); try send(.leftMouseUp, 52)
        XCTAssertEqual(opened, 1, "A small tremble is still a click"); XCTAssertEqual(asked, 0)
        try send(.leftMouseDown, 50); try send(.leftMouseDragged, 60); try send(.leftMouseUp, 60)
        XCTAssertEqual(opened, 1); XCTAssertEqual(asked, 1)
        try send(.leftMouseDown, 50); try send(.leftMouseUp, 400); XCTAssertEqual(opened, 1)
        let window = try await conversation(model)
        XCTAssertGreaterThanOrEqual(views(NativeFileDragSource.Source.self, in: window.contentView).count, 2, "The picture and its file card")
    }

    // MARK: Sending

    func testAMessageThatTakesLongIsShownWhileItIsSent() async throws {
        let model = try await model { [$0.message(1, "Hello")] }, window = try await mount(NativeSendingMessages(model: model).frame(width: 500), width: 500, height: 200)
        var held = true
        server.holds = { call, _ in held && call == "SYNO.Chat.Post.create" }
        server.answers["SYNO.Chat.Post.create"] = { [unowned self] _ in message(9, "On my way") }
        func height() -> CGFloat { window.contentView?.fittingSize.height ?? -1 }
        XCTAssertEqual(height(), 0)
        model.draft = "On my way"
        let sending = Task { await model.send() }
        try await server.wait("on its way") { model.pendingMessages.count == 1 }
        XCTAssertEqual(model.draft, ""); try await settle(window, 5)
        XCTAssertEqual(height(), 0, "A quick answer shows nothing extra")
        try await server.wait("shown") { window.contentView?.layoutSubtreeIfNeeded(); return height() > 15 }
        held = false; await sending.value; try await settle(window, 5)
        XCTAssertEqual(height(), 0); XCTAssertEqual(model.posts.last?.message, "On my way")
    }
    func testReturnInACaptionSendsAndStepsThroughSeparateCaptions() async throws {
        let model = try await model { [$0.message(1, "Hello")] }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("everyday-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let files = ["One.txt", "Two.txt"].map { folder.appendingPathComponent($0) }
        for file in files { try Data("Synthetic".utf8).write(to: file) }
        model.receiveComposerAttachment(.files(files))
        let batch = try XCTUnwrap(model.attachmentBatch), window = try await mount(NativeAttachmentBatchView(model: model, batch: batch), width: 660, height: 560)
        func editors() -> [NativeComposerText.ComposerTextView] { views(NativeComposerText.ComposerTextView.self, in: window.contentView) }
        func press(_ flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            try XCTUnwrap(window.firstResponder as? NativeComposerText.ComposerTextView).keyDown(with: event)
        }
        XCTAssertEqual(editors().count, 2)
        XCTAssertTrue(window.firstResponder === editors().first)
        editors()[0].insertText("First", replacementRange: editors()[0].selectedRange())
        try press(.shift); XCTAssertEqual(batch.items[0].caption, "First\n")
        try press(); try await settle(window, 6)
        XCTAssertTrue(window.firstResponder === editors()[1], "The next file's caption"); XCTAssertNotNil(model.attachmentBatch)
        XCTAssertFalse(batch.sending)
        try press(); try await settle(window, 6)
        XCTAssertEqual(batch.items[0].caption, "First\n")
        XCTAssertTrue(model.uploads.jobs.contains { $0.batch === batch } || batch.items.contains { $0.state != .queued }, "Return in the last caption sends")
    }
    func testTheDeletionQuestionNamesTheMessage() async throws {
        let model = try await model { [$0.message(1, "Lunch at one?"), $0.attachment(2, "Notes.txt", image: false, Data("Notes".utf8))] }
        XCTAssertEqual(model.deletionExcerpt(try XCTUnwrap(model.reviewMessageDeletion(try post(1, model), inThread: false))), "Lunch at one?")
        XCTAssertEqual(model.deletionExcerpt(try XCTUnwrap(model.reviewMessageDeletion(try post(2, model), inThread: false))), "Notes.txt")
    }
}
