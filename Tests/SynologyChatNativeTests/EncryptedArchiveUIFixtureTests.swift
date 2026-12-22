import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class EncryptedArchiveUIFixtureTests:XCTestCase {
    /// Exercise both orderings of AppKit sheet teardown without activating the desktop.
    private final class ArchiveReaderWindow: NSWindow {
        var coveringSheet: NSWindow?
        override var isKeyWindow: Bool { true }
        override var attachedSheet: NSWindow? { coveringSheet ?? super.attachedSheet }
    }

    func testSourceButtonAcceptsFocusAfterTheReaderBecomesKeyBeforeItsSheetDetaches() async throws {
        let bounds = NSRect(x:-10000,y:-10000,width:450,height:100)
        let reader = ArchiveReaderWindow(contentRect:bounds,styleMask:[],backing:.buffered,defer:false)
        let sheet = NSWindow(contentRect:bounds,styleMask:[],backing:.buffered,defer:false)
        reader.isReleasedWhenClosed = false
        sheet.isReleasedWhenClosed = false
        reader.coveringSheet = sheet
        defer { reader.coveringSheet = nil;reader.contentView = nil;reader.close();sheet.close() }
        var opens = 0
        var focuses = 0
        let host = NSHostingView(rootView:ArchiveAttachmentButton(filename:"Newly paged attachment.pdf",symbol:"doc",
            focusRequested:true,didFocus:{ focuses += 1 },open:{ opens += 1 }))
        reader.contentView = host
        host.layoutSubtreeIfNeeded()
        NotificationCenter.default.post(name:NSWindow.didBecomeKeyNotification,object:reader)
        try await Task.sleep(nanoseconds:30_000_000)
        XCTAssertEqual(focuses,0)
        reader.coveringSheet = nil
        NotificationCenter.default.post(name:NSWindow.didEndSheetNotification,object:reader)
        for _ in 0..<30 where focuses == 0 { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertEqual(focuses,1)
        let target = try XCTUnwrap(reader.firstResponder as? NSButton)
        XCTAssertEqual(target.title,"Newly paged attachment.pdf")
        target.performClick(nil)
        XCTAssertEqual(opens,1)
        XCTAssertFalse(reader.isVisible)
    }

    func testIsolatedArchiveFixtureBootstrapsLockedAndExercisesActualUnlockReadAndRelock() async throws {
        let m = try await NativeEncryptedArchiveUIFixture.makeModel()
        defer { m.signOutLocally() }
        XCTAssertTrue(m.connected);XCTAssertFalse(m.encryptionUnlocked)
        XCTAssertTrue(m.channels.isEmpty);XCTAssertEqual(m.userID,10)
        let names = try await m.loadArchiveNames(kind:.private)
        XCTAssertEqual(names,["Synthetic encrypted archive"])
        let archives = try await m.loadArchives(kind:.private,name:names[0])
        let archive = try XCTUnwrap(archives.first)
        XCTAssertFalse(m.canReadArchive(archive))
        try m.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        XCTAssertTrue(m.canReadArchive(archive))
        let posts = try await m.loadArchivePosts(kind:.private,name:names[0],archive:archive)
        XCTAssertEqual(posts.map(\.id),[1,10,11,12,13,14])
        XCTAssertEqual(m.archiveMessageText(posts[0],archive:archive),"Synthetic archived root — café 👋")
        let file = try XCTUnwrap(posts.first { $0.id == 10 })
        XCTAssertEqual(m.archiveFilename(file,archive:archive),"Synthetic encrypted note.txt")
        let data = try await m.archivedAttachmentPreview(kind:.private,name:names[0],archive:archive,post:file,maximumBytes:1024,expectedAccount:m.accountGeneration)
        XCTAssertEqual(String(decoding:data,as:UTF8.self),"Synthetic encrypted archive text.\nNo private data.\n")
        let replies = try await m.loadArchivePosts(kind:.private,name:names[0],archive:archive,threadID:1)
        XCTAssertEqual(replies.map(\.id),[2])
        let result = try await m.searchArchivedMessages(kind:.private,name:names[0],scopes:[archive],query:"",collection:.files)
        XCTAssertEqual(result.matches.count,5)
        m.lockEncryption(reload:false)
        XCTAssertFalse(m.canReadArchive(archive));XCTAssertFalse(m.canOpenArchiveAttachment(file,archive:archive))
    }

    func testSavedArchiveFileReviewSurvivesAnUnrelatedChannelRefreshAndRetiresOnRelock() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel()
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let archives = try await model.loadArchives(kind: .private, name: name)
        let archive = try XCTUnwrap(archives.first)
        try model.unlockEncryption(password: NativeEncryptedArchiveUIFixture.syntheticPassword)
        let posts = try await model.loadArchivePosts(kind: .private, name: name, archive: archive)
        let attachment = try XCTUnwrap(posts.first { $0.id == 10 })
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try await model.saveArchivedAttachment(kind: .private, name: name, archive: archive, post: attachment,
                                               to: file, expectedAccount: model.accountGeneration)
        let record = try XCTUnwrap(model.downloadHistory.first)
        var opened: [URL] = []
        await model.openDownload(record.id, opener: { opened.append($0); return true }, confirmOpening: { _ in
            model.channels = []
            XCTAssertTrue(model.canUseSavedDownload(record))
            return .open
        })
        XCTAssertEqual(opened, [file])
        await model.openDownload(record.id, opener: { opened.append($0); return true }, confirmOpening: { _ in
            model.lockEncryption(reload: false)
            XCTAssertFalse(model.canUseSavedDownload(record))
            return .open
        })
        XCTAssertEqual(opened, [file])
    }

    func testDetachedArchivePDFReleasesItsDocumentWhenArchiveRelocks() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel()
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let archives = try await model.loadArchives(kind: .private, name: name)
        let archive = try XCTUnwrap(archives.first)
        try model.unlockEncryption(password: NativeEncryptedArchiveUIFixture.syntheticPassword)
        let rows = try await model.loadArchivePosts(kind: .private, name: name, archive: archive)
        let post = try XCTUnwrap(rows.first { $0.id == 13 })
        let viewer = try XCTUnwrap(model.originalWindow(for: .archive(.private, name, archive, post), style: .dark))
        let window = try XCTUnwrap(viewer.window)
        let host = try XCTUnwrap(window.contentView)
        window.alphaValue = 0
        window.orderBack(nil)
        await viewer.task?.value
        func pdfView(in view: NSView) -> PDFView? {
            if let pdf = view as? PDFView { return pdf }
            return view.subviews.lazy.compactMap(pdfView).first
        }
        weak var document: PDFDocument?
        // Keep temporary PDFKit getters and selections out of the async frame
        // that measures deallocation. The caller deliberately retains the reader.
        func selectAndRelock() async throws -> PDFView {
            for _ in 0..<100 {
                // PDFKit's document getter may return an autoreleased reference.
                // Drain the test's AppKit reads before measuring the reader's ownership.
                autoreleasepool {
                    host.layoutSubtreeIfNeeded()
                    document = pdfView(in: host)?.document
                }
                if document != nil { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let reader = try XCTUnwrap(pdfView(in: host))
            try autoreleasepool {
                XCTAssertEqual(document?.pageCount, 2)
                let page = try XCTUnwrap(reader.document?.page(at: 1))
                let selection = try XCTUnwrap(page.selection(for: NSRange(location: 0, length: 2)))
                reader.go(to: page)
                reader.setCurrentSelection(selection, animate: false)
                reader.highlightedSelections = [selection]
                XCTAssertNotNil(reader.currentSelection)
                XCTAssertEqual(reader.highlightedSelections?.count, 1)
            }
            model.lockEncryption(reload: false)
            XCTAssertNil(viewer.display)
            XCTAssertNil(window.contentView)
            XCTAssertNil(reader.document)
            XCTAssertNil(reader.currentSelection)
            XCTAssertTrue(reader.highlightedSelections?.isEmpty ?? true)
            return reader
        }
        let reader = try await selectAndRelock()
        for _ in 0..<100 {
            guard autoreleasepool(invoking: { document != nil }) else { break }
            autoreleasepool { host.layoutSubtreeIfNeeded() }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        withExtendedLifetime(reader) { XCTAssertNil(document) }
    }

    func testDetachedArchiveOriginalClosesAndReleasesDecryptedImageOnLock() async throws {
        let read = expectation(description: "One encrypted original read across reconnection")
        read.assertForOverFulfill = true
        let model = try await NativeEncryptedArchiveUIFixture.makeModel(didReadAttachment: { _ in read.fulfill() })
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let archives = try await model.loadArchives(kind: .private, name: name)
        let archive = try XCTUnwrap(archives.first)
        try model.unlockEncryption(password: NativeEncryptedArchiveUIFixture.syntheticPassword)
        let files = try await model.loadArchivePosts(kind: .private, name: name, archive: archive)
        let image = try XCTUnwrap(files.first { $0.id == 12 })
        let source = NativeChatPreviewModel.AttachmentSource.archive(.private, name, archive, image)
        let viewer = try XCTUnwrap(model.originalWindow(for: source, style: .dark))
        await viewer.task?.value
        XCTAssertNotNil(viewer.image?.image)
        XCTAssertNil(viewer.failure)
        let original = try XCTUnwrap(viewer.image?.image)
        let opening = viewer.task
        model.collectionResyncs.send(model.accountGeneration)
        XCTAssertNotEqual(viewer.task, opening)
        await viewer.task?.value
        XCTAssertTrue(viewer.image?.image === original)
        XCTAssertNil(viewer.failure)
        await fulfillment(of: [read], timeout: 1)
        model.lockEncryption(reload: false)
        XCTAssertNil(viewer.display)
        XCTAssertNil(viewer.window?.contentView)
        XCTAssertNil(model.originalWindow(for: source, style: .dark))
    }

    func testFilesSearchContextCanReachTheNextImagePastTextOnlyPages() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel(pagedImages:true)
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let archives = try await model.loadArchives(kind:.private,name:name)
        try model.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        let archive = try XCTUnwrap(archives.first)
        let files = try await model.searchArchivedMessages(kind:.private,name:name,scopes:archives,query:"",collection:.files)
        for (matchID, followingID, root) in [(Int64(12),Int64(80),nil as Int64?),(3,160,1)] {
            let match = try XCTUnwrap(files.matches.first { $0.post.id == matchID })
            let context = try await model.archivedMessageContext(kind:.private,name:name,match:match)
            XCTAssertEqual(context.root?.id,root)
            let boundary = try XCTUnwrap(context.posts.last?.id)
            XCTAssertLessThan(boundary,followingID)
            XCTAssertTrue(context.posts.contains { $0.id == matchID })
            let next = try await model.adjacentArchiveImage(kind:.private,name:name,archive:archive,from:boundary,direction:.newer,threadID:root)
            XCTAssertEqual(next.image?.id,followingID)
            XCTAssertGreaterThan(next.posts.count,30)
            XCTAssertTrue(next.posts.allSatisfy { $0.id > boundary && ($0.thread_id ?? 0) == (root ?? 0) })
            let combined = ChatTimeline.merge(context.posts,next.posts)
            XCTAssertTrue(combined.contains { $0.id == followingID })
            let last = try XCTUnwrap(next.posts.last)
            let end = try await model.adjacentArchiveImage(kind:.private,name:name,archive:archive,from:last.id,direction:.newer,threadID:root)
            XCTAssertNil(end.image)
            XCTAssertTrue(end.exhausted)
        }
        let firstReply = try await model.adjacentArchiveImage(kind:.private,name:name,archive:archive,from:1,direction:.newer,threadID:1)
        XCTAssertEqual(firstReply.image?.id,3)
        XCTAssertEqual(firstReply.posts.first?.id,2)
    }

    func testHostedGalleryArrowsReadTheNewerOriginalAndThenItsLoadedNeighbor() async throws {
        try await checkHostedGalleryNavigation(clickCanvas: false)
    }

    func testHostedGalleryCanvasClickPagesToTheNewerOriginalAndItsNeighbor() async throws {
        try await checkHostedGalleryNavigation(clickCanvas: true)
    }

    private func checkHostedGalleryNavigation(clickCanvas: Bool) async throws {
        let initial = expectation(description:"Viewer opens the search match")
        let newer = expectation(description:"Viewer requests the nearest newer original")
        let neighbor = expectation(description:"Viewer requests the next locally loaded original")
        let model = try await NativeEncryptedArchiveUIFixture.makeModel(pagedImages:true,didReadAttachment:{ id in
            switch id {
            case 12: initial.fulfill()
            case 80: newer.fulfill()
            case 81: neighbor.fulfill()
            default: XCTFail("Unexpected gallery original \(id)")
            }
        })
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let archives = try await model.loadArchives(kind:.private,name:name)
        try model.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        let files = try await model.searchArchivedMessages(kind:.private,name:name,scopes:archives,query:"",collection:.files)
        let match = try XCTUnwrap(files.matches.first { $0.post.id == 12 })
        let context = try await model.archivedMessageContext(kind:.private,name:name,match:match)
        let cursor = try XCTUnwrap(context.posts.last?.id)
        let fetched = expectation(description:"Navigation fetched a newer archive page")
        var sourceIDs: [Int64] = []
        var host: NSHostingView<NativeArchiveAttachmentView>?
        func viewer(_ rows: [ChatPost], hasMore: Bool) -> NativeArchiveAttachmentView {
            NativeArchiveAttachmentView(model:model,kind:.private,name:name,archive:match.archive,post:match.post,context:rows,
                rootID:nil,hasOlder:false,hasNewer:hasMore,loadPage:{ direction, fromRoot in
                    XCTAssertEqual(direction,.newer)
                    XCTAssertFalse(fromRoot)
                    let page = try await model.adjacentArchiveImage(kind:.private,name:name,archive:match.archive,from:cursor,direction:direction,threadID:nil)
                    host?.rootView = viewer(ChatTimeline.merge(rows,page.posts),hasMore:false)
                    fetched.fulfill()
                    return page.image
                },showMessage:{ sourceIDs.append($0.id) })
        }
        _ = NSApplication.shared
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:940,height:650),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView:viewer(context.posts,hasMore:true))
        host = view;window.contentView = view
        if clickCanvas {
            window.alphaValue = 0
            window.orderBack(nil)
        }
        defer { host = nil;window.orderOut(nil);window.contentView = nil;window.close() }
        view.layoutSubtreeIfNeeded()
        let arrow = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:window.windowNumber,context:nil,characters:"\u{f703}",charactersIgnoringModifiers:"\u{f703}",isARepeat:false,keyCode:124))
        func advance() async throws {
            guard clickCanvas else {
                XCTAssertTrue(view.performKeyEquivalent(with: arrow))
                return
            }
            func raster(in node: NSView) -> NativePlaybackImageView? {
                if let raster = node as? NativePlaybackImageView { return raster }
                return node.subviews.lazy.compactMap { raster(in: $0) }.first
            }
            for _ in 0..<100 {
                view.layoutSubtreeIfNeeded()
                if let scroll = raster(in: view)?.enclosingScrollView {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    let rect = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
                    let point = NSPoint(x: rect.minX + rect.width * 0.35, y: rect.midY)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                        window.sendEvent(event)
                        try await Task.sleep(nanoseconds: 30_000_000)
                    }
                    return
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("The archive never displayed its image canvas")
        }
        await fulfillment(of:[initial],timeout:3)
        try await advance()
        await fulfillment(of:[fetched,newer],timeout:3,enforceOrder:true)
        view.layoutSubtreeIfNeeded()
        try await advance()
        await fulfillment(of:[neighbor],timeout:3)
        XCTAssertTrue(sourceIDs.isEmpty)
        let jump = try sourceShortcut()
        XCTAssertTrue(view.performKeyEquivalent(with:jump))
        XCTAssertEqual(sourceIDs,[81])
        if clickCanvas { XCTAssertEqual(window.alphaValue, 0) } else { XCTAssertFalse(window.isVisible) }
    }

    func testArchiveReaderRestoresFocusAndReopensForwardPagedImage() async throws {
        try await checkReturnToFile(startID:12, nextFilename:"Recent archive image.png", selectedID:81, filename:"Latest archive animation.gif")
    }

    func testArchiveThreadRestoresFocusAndReopensForwardPagedReplyImage() async throws {
        try await checkReturnToFile(startID:3, nextFilename:"Recent reply image.png", selectedID:161, filename:"Latest reply image.png")
    }

    private func checkReturnToFile(startID: Int64, nextFilename: String, selectedID: Int64, filename: String) async throws {
        // The archive also reads the original for the picture it shows in the message, so only reads after returning count.
        var imageReads = 0
        let model = try await NativeEncryptedArchiveUIFixture.makeModel(pagedImages:true,didReadAttachment:{ id in
            if id == selectedID { imageReads += 1 }
        })
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let periods = try await model.loadArchives(kind:.private,name:name)
        try model.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        let files = try await model.searchArchivedMessages(kind:.private,name:name,scopes:periods,query:"",collection:.files)
        let match = try XCTUnwrap(files.matches.first { $0.post.id == startID })
        let priorWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let host = NSHostingView(rootView:NativeArchivesView(model:model,fixtureName:name,fixtureMatch:match))
        let window = ArchiveReaderWindow(contentRect:NSRect(x:-10000,y:-10000,width:940,height:650),styleMask:[.titled],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil;window.close() }
        func waitFor(_ description: String, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(3)
            while !condition() && Date() < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds:15_000_000)
            }
            XCTAssertTrue(condition(),description)
        }
        let initialName = model.archiveFilename(match.post,archive:match.archive)
        try await waitFor("Initial search result gets keyboard focus") { (window.firstResponder as? NSButton)?.title == initialName }
        let first = try XCTUnwrap(window.firstResponder as? ArchiveAttachmentButton.Button)
        first.performClick(nil)
        func displays(_ filename: String, in node: NSView) -> Bool {
            if let raster = node as? NSImageView, raster.image != nil, raster.accessibilityLabel() == filename { return true }
            return node.subviews.contains { displays(filename,in:$0) }
        }
        func galleryShowing(_ filename: String) -> NSView? {
            NSApp.windows.filter { $0 !== window && !priorWindows.contains(ObjectIdentifier($0)) }.compactMap(\.contentView).first { displays(filename,in:$0) }
        }
        try await waitFor("Opening the attachment loads its image in the gallery") { galleryShowing(initialName) != nil }
        let gallery = try XCTUnwrap(galleryShowing(initialName))
        let right = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:gallery.window?.windowNumber ?? 0,context:nil,characters:"\u{f703}",charactersIgnoringModifiers:"\u{f703}",isARepeat:false,keyCode:124))
        XCTAssertTrue(gallery.performKeyEquivalent(with:right))
        try await waitFor("Paged to the next original") { displays(nextFilename,in:gallery) }
        XCTAssertTrue(gallery.performKeyEquivalent(with:right))
        try await waitFor("Paged to the selected image") { displays(filename,in:gallery) }
        XCTAssertTrue(gallery.performKeyEquivalent(with:try sourceShortcut()))
        try await waitFor("Reader focuses the selected file after returning from the gallery") {
            (window.firstResponder as? NSButton)?.title == filename
        }
        let selected = try XCTUnwrap(window.firstResponder as? ArchiveAttachmentButton.Button)
        XCTAssertEqual(selected.title,filename)
        XCTAssertFalse(selected.visibleRect.isEmpty)
        try await waitFor("The gallery closed") { galleryShowing(filename) == nil }
        for type in [NSEvent.EventType.keyDown,.keyUp] {
            let space = try XCTUnwrap(NSEvent.keyEvent(with:type,location:.zero,modifierFlags:[],
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
                characters:" ",charactersIgnoringModifiers:" ",isARepeat:false,keyCode:49))
            window.sendEvent(space)
        }
        try await waitFor("Reopened the selected image") { galleryShowing(filename) != nil }
        XCTAssertGreaterThanOrEqual(imageReads,2,"The selected original is fetched again from its focused source")
        XCTAssertFalse(window.isVisible)
    }
    private func sourceShortcut() throws -> NSEvent {
        let key = try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:38,keyDown:true))
        key.flags = [.maskCommand,.maskShift]
        return try XCTUnwrap(NSEvent(cgEvent:key))
    }

    func testArchivedDocumentReturnsItsOwnSourceAndRelockingDisablesTheShortcut() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel()
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let periods = try await model.loadArchives(kind:.private,name:name)
        let archive = try XCTUnwrap(periods.first)
        try model.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        let rows = try await model.loadArchivePosts(kind:.private,name:name,archive:archive)
        let pdf = try XCTUnwrap(rows.first { $0.id == 13 })
        XCTAssertFalse(model.isArchiveImage(pdf,archive:archive))
        var sources:[Int64] = []
        let view = NSHostingView(rootView:NativeArchiveAttachmentView(model:model,kind:.private,name:name,archive:archive,
            post:pdf,context:rows,rootID:nil,hasOlder:false,hasNewer:false,loadPage:{ _,_ in nil },showMessage:{ sources.append($0.id) }))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:940,height:650),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil;window.close() }
        view.layoutSubtreeIfNeeded()
        let jump = try sourceShortcut()
        try await Task.sleep(nanoseconds:50_000_000)
        XCTAssertTrue(view.performKeyEquivalent(with:jump))
        XCTAssertEqual(sources,[13])
        model.lockEncryption(reload:false)
        _ = view.performKeyEquivalent(with:jump)
        XCTAssertEqual(sources,[13])
        XCTAssertFalse(window.isVisible)
    }

    func testArchivedFiniteAnimationsReplaySaveTheirOriginalBytesAndReleaseOnLock() async throws {
        for (name,ext,passes) in [("GallerySinglePass","gif",1),("GalleryMotion","apng",3),("GalleryMotion","webp",3)] {
            try await checkArchivedAnimation(name:name,ext:ext,passes:passes)
        }
    }

    private func checkArchivedAnimation(name: String, ext: String, passes: Int) async throws {
        _ = NSApplication.shared
        let file = try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:ext,subdirectory:"Fixtures"))
        let data = try Data(contentsOf:file)
        let model = try await NativeEncryptedArchiveUIFixture.makeModel(pagedImages:true,animation:(file.lastPathComponent,data))
        defer { model.signOutLocally() }
        let channel = "Synthetic encrypted archive"
        let periods = try await model.loadArchives(kind:.private,name:channel)
        let archive = try XCTUnwrap(periods.first)
        try model.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        let posts = try await model.loadArchivePosts(kind:.private,name:channel,archive:archive)
        let post = try XCTUnwrap(posts.first { $0.id == 81 })
        XCTAssertEqual(model.archiveFilename(post,archive:archive),file.lastPathComponent)
        let viewer = NativeArchiveAttachmentView(model:model,kind:.private,name:channel,archive:archive,post:post,
            context:posts,rootID:nil,hasOlder:false,hasNewer:false,loadPage:{ _,_ in nil },showMessage:{ _ in })
        let host = NSHostingView(rootView:viewer)
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:780,height:600),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil;window.close() }
        func raster(_ view: NSView) -> NativePlaybackImageView? {
            if let v = view as? NativePlaybackImageView, v.accessibilityLabel() == file.lastPathComponent { return v }
            return view.subviews.lazy.compactMap(raster).first
        }
        for _ in 0..<150 where raster(host)?.image == nil {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:10_000_000)
        }
        weak var view = raster(host)
        weak var decoded = view?.image
        XCTAssertEqual(decoded?.playbackFrames?.loopCount,passes,ext)
        func isGreen() throws -> Bool {
            let view = try XCTUnwrap(raster(host))
            let pixels = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in:view.bounds))
            view.cacheDisplay(in:view.bounds,to:pixels)
            let c = try XCTUnwrap(pixels.colorAt(x:pixels.pixelsWide/2,y:pixels.pixelsHigh/2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(max(c.greenComponent,c.blueComponent),0.4,ext)
            return c.greenComponent > c.redComponent
        }
        let space = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:window.windowNumber,context:nil,characters:" ",charactersIgnoringModifiers:" ",isARepeat:false,keyCode:49))
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { XCTAssertTrue(host.performKeyEquivalent(with:space)) }
        var colours:[Bool] = []
        let deadline = ProcessInfo.processInfo.systemUptime + Double(passes) * 1.05 + 0.3
        while ProcessInfo.processInfo.systemUptime < deadline {
            let colour = try isGreen()
            if colours.last != colour { colours.append(colour) }
            try await Task.sleep(nanoseconds:25_000_000)
        }
        XCTAssertEqual(colours,Array(repeating:[true,false],count:passes).flatMap { $0 },ext)
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await Task.sleep(nanoseconds:80_000_000)
        XCTAssertTrue(try isGreen(),ext)

        let saved = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+"."+ext)
        defer { try? FileManager.default.removeItem(at:saved) }
        try await model.saveArchivedAttachment(kind:.private,name:channel,archive:archive,post:post,to:saved,expectedAccount:model.accountGeneration)
        XCTAssertEqual(try Data(contentsOf:saved),data)
        model.lockEncryption(reload:false)
        for _ in 0..<100 where decoded != nil {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:10_000_000)
        }
        XCTAssertNil(view?.image)
        XCTAssertNil(decoded)
        XCTAssertFalse(window.isVisible)
    }

    func testArchivedGIFKeepsItsFramesAndStopsPlaybackWhenLocked() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel(pagedImages:true)
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let periods = try await model.loadArchives(kind:.private,name:name)
        let archive = try XCTUnwrap(periods.first)
        try model.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        let rows = try await model.loadArchivePosts(kind:.private,name:name,archive:archive)
        let post = try XCTUnwrap(rows.first { $0.id == 81 })
        let filename = model.archiveFilename(post,archive:archive)
        XCTAssertEqual(filename,"Latest archive animation.gif")
        let viewer = NativeArchiveAttachmentView(model:model,kind:.private,name:name,archive:archive,post:post,
            context:rows,rootID:nil,hasOlder:false,hasNewer:false,loadPage:{ _,_ in nil },showMessage:{ _ in })
        let host = NSHostingView(rootView:viewer.environment(\.displayScale,2))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:940,height:650),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil;window.close() }
        func raster(in node:NSView) -> NSImageView? {
            if let image = node as? NSImageView,image.accessibilityLabel() == filename { return image }
            return node.subviews.lazy.compactMap { raster(in:$0) }.first
        }
        func waitFor(_ condition:() -> Bool) async throws {
            let deadline = Date().addingTimeInterval(3)
            while !condition() && Date() < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds:10_000_000)
            }
        }
        try await waitFor { raster(in:host)?.image != nil }
        let imageView = try XCTUnwrap(raster(in:host),"The archived GIF must render in the animation-capable image view")
        let bitmap = try XCTUnwrap(imageView.image?.representations.compactMap { $0 as? NSBitmapImageRep }.first)
        XCTAssertEqual(bitmap.value(forProperty:.frameCount) as? Int,2)
        func zoomControls(in node:NSView) -> NativeImageViewerKeysView.KeyView? {
            if let keys = node as? NativeImageViewerKeysView.KeyView { return keys }
            return node.subviews.lazy.compactMap { zoomControls(in:$0) }.first
        }
        let keys = try XCTUnwrap(zoomControls(in:host))
        let controls = try XCTUnwrap(keys.parent)
        XCTAssertTrue(controls.enabled)
        let actualWidth = CGFloat(bitmap.pixelsWide) / 2
        for (action,expectedWidth) in [(NativeViewerZoomKeys.Action.zoomIn,actualWidth * 1.5),
                                        (.actualSize,actualWidth),(.zoomOut,actualWidth * 0.75),(.fit,actualWidth)] {
            controls.action(action)
            try await waitFor { abs(imageView.bounds.width - expectedWidth) <= 1 }
            XCTAssertEqual(imageView.bounds.width,expectedWidth,accuracy:1)
        }

        NotificationCenter.default.post(name:NSApplication.didResignActiveNotification,object:NSApp)
        try await waitFor { !imageView.animates }
        XCTAssertFalse(imageView.animates)
        func paintedFrame() throws -> String {
            let bounds = imageView.bounds
            let pixels = try XCTUnwrap(imageView.bitmapImageRepForCachingDisplay(in:bounds))
            imageView.cacheDisplay(in:bounds,to:pixels)
            let swatch = try XCTUnwrap(pixels.colorAt(x:pixels.pixelsWide / 4,y:pixels.pixelsHigh / 8)?.usingColorSpace(.sRGB))
            if swatch.greenComponent > swatch.redComponent && swatch.greenComponent > swatch.blueComponent { return "green" }
            if swatch.blueComponent > swatch.greenComponent && swatch.redComponent > swatch.greenComponent { return "purple" }
            return "other"
        }
        let autoplay = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
        try await waitFor { imageView.animates == autoplay }
        XCTAssertEqual(imageView.animates,autoplay)
        let space = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:window.windowNumber,context:nil,characters:" ",charactersIgnoringModifiers:" ",isARepeat:false,keyCode:49))
        if !autoplay { XCTAssertTrue(host.performKeyEquivalent(with:space)) }
        try await waitFor { imageView.animates }
        var seen = Set<String>()
        for _ in 0..<40 {
            let colour = try paintedFrame()
            seen.insert(colour)
            if seen.contains("green") && colour == "purple" { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        XCTAssertEqual(seen,["green","purple"])
        XCTAssertEqual(try paintedFrame(),"purple")
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await waitFor { !imageView.animates }
        for _ in 0..<12 {
            XCTAssertEqual(try paintedFrame(),"purple")
            try await Task.sleep(nanoseconds:100_000_000)
        }
        NotificationCenter.default.post(name:NSApplication.didResignActiveNotification,object:NSApp)
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
        try await Task.sleep(nanoseconds:100_000_000)
        XCTAssertFalse(imageView.animates)
        XCTAssertTrue(host.performKeyEquivalent(with:space))
        try await waitFor { imageView.animates }
        var resumed = false
        for _ in 0..<30 {
            if try paintedFrame() == "green" { resumed = true;break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        XCTAssertTrue(resumed)
        NotificationCenter.default.post(name:NSApplication.didResignActiveNotification,object:NSApp)
        try await waitFor { !imageView.animates }
        XCTAssertFalse(imageView.animates)
        let inactiveColour = try paintedFrame()
        for _ in 0..<10 {
            try await Task.sleep(nanoseconds:100_000_000)
            XCTAssertEqual(try paintedFrame(),inactiveColour)
        }
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification,object:NSApp)
        try await waitFor { imageView.animates }
        XCTAssertTrue(imageView.animates)
        model.lockEncryption(reload:false)
        try await waitFor { imageView.image == nil }
        XCTAssertNil(imageView.image)
        XCTAssertFalse(keys.isMonitoring)
        XCTAssertFalse(imageView.animates)
        XCTAssertFalse(window.isVisible)
    }

    func testEarlierImagesCrossTextPagesWithinTheSelectedArchiveOrThread() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel(pagedImages:true)
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let archives = try await model.loadArchives(kind:.private,name:name)
        let archive = try XCTUnwrap(archives.first)
        try model.unlockEncryption(password:NativeEncryptedArchiveUIFixture.syntheticPassword)
        for (root, recentID, olderID) in [(nil as Int64?,Int64(80),Int64(12)),(1,160,3)] {
            let recent = try await model.loadArchivePosts(kind:.private,name:name,archive:archive,threadID:root)
            XCTAssertEqual(recent.count,30)
            XCTAssertEqual(recent.filter { model.isArchiveImage($0,archive:archive) }.map(\.id),[recentID,recentID+1])
            let cursor = try XCTUnwrap(recent.first?.id)
            let earlier = try await model.adjacentArchiveImage(kind:.private,name:name,archive:archive,from:cursor,direction:.older,threadID:root)
            XCTAssertGreaterThan(earlier.posts.count,30)
            XCTAssertEqual(earlier.image?.id,olderID)
            XCTAssertTrue(earlier.posts.allSatisfy { $0.id < cursor && ($0.thread_id ?? 0) == (root ?? 0) })
            let firstImage: Int64 = root == nil ? 11 : 3
            let end = try await model.adjacentArchiveImage(kind:.private,name:name,archive:archive,from:firstImage,direction:.older,threadID:root)
            XCTAssertNil(end.image)
            XCTAssertTrue(end.exhausted)
        }
        model.lockEncryption(reload:false)
        do {
            _ = try await model.adjacentArchiveImage(kind:.private,name:name,archive:archive,from:1,direction:.older,threadID:nil)
            XCTFail("A locked archive must reject navigation even at the first message")
        } catch { XCTAssertFalse(model.canReadArchive(archive)) }
    }
}
