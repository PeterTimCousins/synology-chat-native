import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class SwarmDownloadsTests: XCTestCase {
    override func setUp() { super.setUp(); SwarmDownloadsServer.reset() }
    override func tearDown() { SwarmDownloadsServer.reset(); super.tearDown() }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-downloads-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func post(_ id: Int64 = 100, name: String = "saved.txt", size: Int? = nil, image: Bool = false, thread: Int64 = 0, channel: Int64 = 93) throws -> ChatPost {
        var file: [String: Any] = ["name": name, "is_image": image]
        if let size { file["size"] = size }
        return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: [
            "post_id": id, "channel_id": channel, "creator_id": 10, "thread_id": thread, "message": "", "create_at": 1000, "type": "file", "file_props": file]))
    }
    private func channel(_ id: Int64 = 93, encrypted: Bool = false, envelope: String? = nil) throws -> ChatChannel {
        var object: [String: Any] = ["channel_id": id, "name": "Synthetic \(id)", "type": "private", "encrypted": encrypted, "unread": 0]
        if let envelope { object["channel_key_enc"] = envelope }
        return try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: object))
    }
    private func model(keys: ChatEncryptionSession? = nil, folder: URL? = nil) async throws -> NativeChatPreviewModel {
        func network() -> URLSession {
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SwarmDownloadsServer.self]
            return URLSession(configuration: config)
        }
        let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://swarm-downloads.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                    network: network(), makeAttachmentNetwork: network)
        try await api.discover()
        let model = NativeChatPreviewModel(client: api, restoreNotificationPreference: false, encryption: keys, downloadPreferences: .init(defaults: nil))
        // Never the real Downloads folder.
        model.downloadPreferences.chooseFolder(try folder ?? directory())
        model.connected = true; model.liveStatus = .live; model.channels = [try channel()]; model.selection = 93
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func settle(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), what)
    }
    private var otherFile: Data { Data("Somebody else's file".utf8) }

    // MARK: Saving

    func testAFileThatAppearsDuringTheTransferIsNotReplaced() async throws {
        let folder = try directory(), model = try await model(folder: folder), taken = folder.appendingPathComponent("saved.txt")
        SwarmDownloadsServer.onFile = { try? Data("Somebody else's file".utf8).write(to: taken) }
        await model.saveAttachment(try post())
        let record = try XCTUnwrap(model.downloadHistory.first), saved = try XCTUnwrap(record.destination)
        XCTAssertEqual(record.state, .saved)
        XCTAssertEqual(try Data(contentsOf: taken), otherFile)
        XCTAssertEqual(saved.lastPathComponent, "saved copy.txt")
        XCTAssertEqual(record.filename, "saved copy.txt")
        XCTAssertEqual(try Data(contentsOf: saved), SwarmDownloadsServer.payload)
        XCTAssertTrue(model.visibleNotices.contains { $0.kind == .saved && $0.text.contains("saved copy.txt") })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2, "No temporary file is left")
    }

    func testAPlaceChosenInTheSavePanelIsStillReplaced() async throws {
        let folder = try directory(), model = try await model(), chosen = folder.appendingPathComponent("saved.txt")
        try otherFile.write(to: chosen)
        await model.saveAttachment(try post(), chooseDestination: { _ in chosen })
        XCTAssertEqual(try Data(contentsOf: chosen), SwarmDownloadsServer.payload)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["saved.txt"])
    }

    func testStoppingASaveThatFoundItsNameTakenLeavesNothingBehind() async throws {
        let folder = try directory(), model = try await model(folder: folder), taken = folder.appendingPathComponent("saved.txt")
        SwarmDownloadsServer.onFile = { try? Data("Somebody else's file".utf8).write(to: taken) }
        SwarmDownloadsServer.holds = true
        let save = Task { await model.saveAttachment(try! self.post()) }
        try await settle("The transfer runs") { SwarmDownloadsServer.isHolding }
        model.cancelDownload(postID: 100)
        SwarmDownloadsServer.release()
        await save.value
        XCTAssertEqual(model.downloadHistory.first?.state, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["saved.txt"])
        XCTAssertEqual(try Data(contentsOf: taken), otherFile)
    }

    func testAFailedSaveSaysWhyAndKeepsTheDownloadFolder() async throws {
        let folder = try directory(), model = try await model(folder: folder)
        SwarmDownloadsServer.refuses = true
        await model.saveAttachment(try post())
        XCTAssertEqual(model.downloadHistory.first?.state, .failed)
        XCTAssertEqual(model.downloadHistory.first?.resultText?.failed, true)
        XCTAssertEqual(model.downloadPreferences.lastFolder?.path, folder.path)
    }

    func testAMissingFolderIsKeptWhenDownloadsStandsInForIt() throws {
        let usual = try XCTUnwrap(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
        let preferences = ChatDownloadPreferences(defaults: nil), folder = try directory()
        preferences.chooseFolder(folder)
        try FileManager.default.removeItem(at: folder)
        preferences.remember(destination: usual.appendingPathComponent("a.txt")) // Only the name is looked at.
        XCTAssertEqual(preferences.lastFolder?.path, folder.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        preferences.remember(destination: usual.appendingPathComponent("a.txt"))
        XCTAssertFalse(preferences.usesOwnFolder, "With the folder there, Downloads was chosen")
    }

    func testPendingNamesThatDifferOnlyInCapitalsAreTaken() async throws {
        let folder = try directory()
        let next = await ChatSavedDownloadFile.suggestedDestination(filename: "report.PDF", preferredFolder: folder, pending: [folder.appendingPathComponent("Report.pdf")])
        XCTAssertEqual(next.lastPathComponent, "report copy.PDF")
    }

    func testADraggedFileShowsProgressAndCanBeStopped() async throws {
        let folder = try directory(), model = try await model(), target = try post(), place = folder.appendingPathComponent("saved.txt")
        SwarmDownloadsServer.holds = true
        let drag = Task { try await model.writeDraggedFile(target, to: place) }
        try await settle("The transfer runs") { SwarmDownloadsServer.isHolding }
        XCTAssertTrue(model.downloading.contains(target.id))
        XCTAssertEqual(model.downloadHistory.first?.state, .transferring)
        model.cancelDownload(postID: target.id)
        do { try await drag.value; XCTFail("A stopped drag must report it") } catch { }
        XCTAssertTrue(model.downloading.isEmpty); XCTAssertNil(model.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: place.path))
        SwarmDownloadsServer.holds = false
        try await model.writeDraggedFile(target, to: place)
        XCTAssertEqual(model.downloadHistory.first?.state, .saved)
        XCTAssertEqual(try Data(contentsOf: place), SwarmDownloadsServer.payload)
        // The place was free when the drop began, so what is there now belongs to somebody else.
        let second = folder.appendingPathComponent("second.txt")
        SwarmDownloadsServer.onFile = { try? Data("Somebody else's file".utf8).write(to: second) }
        do { try await model.writeDraggedFile(target, to: second); XCTFail("Must not replace the file") } catch { }
        XCTAssertEqual(try Data(contentsOf: second), otherFile)
        XCTAssertEqual(model.downloadHistory.first?.state, .failed)
    }

    func testSaveAndOpenSaysWhereTheFileIsWhileAnotherQuestionIsOpen() async throws {
        let model = try await model(), first = try post(100), second = try post(101, name: "second.txt")
        await model.saveAttachment(first)
        let record = try XCTUnwrap(model.downloadHistory.first)
        for notice in model.visibleNotices { model.dismissNotice(notice.id) }
        var answer: CheckedContinuation<ChatSavedFileOpening.Decision, Never>?
        let asking = Task { await model.openDownload(record.id, opener: { _ in true }, confirmOpening: { _ in await withCheckedContinuation { answer = $0 } }) }
        try await settle("The question is open") { answer != nil }
        await model.saveAttachment(second, openAfterSaving: { _ in XCTFail("Opened without a question"); return true })
        XCTAssertTrue(model.visibleNotices.contains { $0.kind == .saved && $0.text.contains("second.txt") })
        answer?.resume(returning: .cancel); await asking.value
    }

    func testSaveAndOpenShowsWhyItCouldNotOpen() async throws {
        let model = try await model()
        await model.saveAttachment(try post(), openAfterSaving: { _ in false }, confirmOpening: { _ in .open })
        XCTAssertEqual(model.error, ChatSavedFileOpeningError.couldNotOpen.errorDescription)
        XCTAssertEqual(model.downloadHistory.first?.resultText?.text, ChatSavedFileOpeningError.couldNotOpen.errorDescription)
    }

    func testTheResultBesideTheSaveButtonIsOnlyAboutThisFileAndThisVisit() async throws {
        let model = try await model(), target = try post(), before = Date()
        await model.saveAttachment(target)
        let record = try XCTUnwrap(model.latestDownload(of: target, since: before))
        let result = try XCTUnwrap(record.resultText)
        XCTAssertFalse(result.failed); XCTAssertTrue(result.text.contains("saved.txt"))
        XCTAssertNil(model.latestDownload(of: try post(101), since: before))
        XCTAssertNil(model.latestDownload(of: target, since: Date()))
        record.state = .cancelled
        XCTAssertNil(record.resultText)
    }

    func testOnlyTheSecondClickOfADoubleClickIsIgnoredByCancel() throws {
        func click(_ type: NSEvent.EventType, _ count: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: count, pressure: 0))
        }
        XCTAssertTrue(NativeCancelSaveClick.isSecondOfDoubleClick(try click(.leftMouseUp, 2)))
        XCTAssertFalse(NativeCancelSaveClick.isSecondOfDoubleClick(try click(.leftMouseUp, 1)))
        XCTAssertFalse(NativeCancelSaveClick.isSecondOfDoubleClick(nil), "The keyboard and VoiceOver always work")
    }

    // MARK: Sound

    private func recording(_ id: Int64, thread: Int64 = 0) throws -> ChatPost { try post(id, name: "recording-\(id).wav", size: SwarmDownloadsServer.payload.count, thread: thread) }
    private func silence() {
        let wave = NativeSyntheticMedia.wave()
        SwarmDownloadsServer.payload = Data(wave.prefix(44)) + Data(repeating: 0, count: wave.count - 44)
        SwarmDownloadsServer.ranges = true
    }
    private func play(_ post: ChatPost, in model: NativeChatPreviewModel, owner: UUID) async throws -> NativeMediaPlayback {
        model.openInlineAudio(post, ownerID: owner); await model.documentPreviewTask?.value
        guard case .media(let playback) = model.documentPreviewContent else { throw ChatAPIError.invalidResponse }
        return playback
    }

    func testOneRecordingSoundsAtATimeAndTheOtherKeepsItsPlayer() async throws {
        silence()
        let model = try await model(), one = try recording(1), two = try recording(2)
        model.posts = [one, two]
        let first = try await play(one, in: model, owner: UUID())
        XCTAssertTrue(first.isPlaying)
        let second = try await play(two, in: model, owner: UUID())
        // AVPlayer can report the first start once more after its pause. That must not stop the second recording.
        try await settle("The first recording is silent") { first.player.rate == 0 }
        XCTAssertFalse(first.isPlaying); XCTAssertNotNil(first.player.currentItem)
        XCTAssertTrue(second.isPlaying)
        XCTAssertEqual(model.playingInlineAudioPostIDs, [2])
        // Its own button, or the controls of a video, start it again.
        first.togglePlayback()
        try await settle("The second recording is silent") { second.player.rate == 0 }
        XCTAssertTrue(first.isPlaying); XCTAssertFalse(second.isPlaying)
        XCTAssertEqual(model.playingInlineAudioPostIDs, [1], "The earlier recording also stays while its message is out of sight")
    }

    func testTheFullPlayerGivesPlaceVolumeAndSpeedBackToTheCard() async throws {
        silence()
        let model = try await model(), target = try recording(1)
        model.posts = [target]
        let player = try await play(target, in: model, owner: UUID())
        player.pause(); player.seek(to: player.duration / 2); player.setVolume(0.25); player.setRate(1.5)
        let place = player.time
        model.expandInlineAudio(); model.closeDocumentPreview()
        let saved = try XCTUnwrap(model.savedRecording(model.recordingIdentity(for: target)))
        XCTAssertEqual(saved.state.position, place, accuracy: 0.05)
        XCTAssertEqual(saved.state.volume.level, 0.25); XCTAssertEqual(saved.state.speed, 1.5)
        let again = try await play(target, in: model, owner: UUID())
        XCTAssertEqual(again.volume, 0.25); XCTAssertEqual(again.rate, 1.5)
    }

    func testOpeningAPictureKeepsThePlaceOfEveryRecording() async throws {
        silence()
        let model = try await model(), one = try recording(1), two = try recording(2), picture = try post(3, name: "picture.png", image: true)
        model.posts = [one, two, picture]
        let first = try await play(one, in: model, owner: UUID())
        let second = try await play(two, in: model, owner: UUID())
        second.pause(); second.seek(to: second.duration / 2); first.togglePlayback()
        model.openImage(picture)
        XCTAssertEqual(model.imageViewerPost?.id, picture.id)
        XCTAssertFalse(first.isPlaying, "Its controls are behind the picture")
        XCTAssertNil(second.player.currentItem)
        XCTAssertEqual(try XCTUnwrap(model.savedRecording(model.recordingIdentity(for: two))).state.position, second.duration / 2, accuracy: 0.05)
    }

    func testClosingAThreadKeepsThePlaceOfItsRecording() async throws {
        silence()
        let model = try await model(), root = try post(10), reply = try recording(11, thread: 10)
        model.posts = [root]; model.threadRoot = root; model.replies = [reply]
        let player = try await play(reply, in: model, owner: UUID())
        player.pause(); player.seek(to: player.duration / 2)
        model.closeThread()
        XCTAssertNil(player.player.currentItem)
        XCTAssertNotNil(model.savedRecording(model.recordingIdentity(for: reply)))
    }

    func testUnlockingEncryptionDoesNotStopARecordingInAnOrdinaryConversation() async throws {
        silence()
        let fixture = try SwarmDownloadsKeys.load()
        SwarmDownloadsServer.keys = ["public_key": fixture.publicKey, "private_key_enc": fixture.wrappedPrivateKey]
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            func network() -> URLSession {
                let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SwarmDownloadsServer.self]
                return URLSession(configuration: config)
            }
            return try ChatAPIClient(session: session, network: network(), makeAttachmentNetwork: network)
        }, downloadPreferences: .init(defaults: nil))
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://swarm-downloads.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                         username: "synthetic", importedFromOfficialApp: false))
        addTeardownBlock { @MainActor in model.signOutLocally() }
        XCTAssertTrue(model.connected); XCTAssertNotNil(model.encryptionKeyPair)
        model.selection = 93; model.liveStatus = .live
        // One is streamed, the other has no known size and is read whole.
        for target in [try recording(1), try post(2, name: "recording-2.wav")] {
            model.posts = [target]
            SwarmDownloadsServer.holds = true
            model.openInlineAudio(target, ownerID: UUID())
            let loading = model.documentPreviewTask
            try await settle("The recording loads") { SwarmDownloadsServer.isHolding }
            try model.unlockEncryption(password: fixture.password)
            SwarmDownloadsServer.release()
            await loading?.value
            XCTAssertNil(model.documentPreviewError)
            guard case .media = model.documentPreviewContent else { return XCTFail("The recording was dropped") }
        }
    }

    // MARK: Files in lists

    func testListsOpenFilesAndPicturesOfAnUnlockedEncryptedConversation() async throws {
        let fixture = try SwarmDownloadsKeys.load(), keys = ChatEncryptionSession()
        try keys.unlock(.init(public_key: fixture.publicKey, private_key_enc: fixture.wrappedPrivateKey), password: fixture.password)
        let model = try await model(keys: keys)
        model.channels = [try channel(), try channel(23, encrypted: true, envelope: fixture.wrappedChannelKey)]; model.selection = 93
        XCTAssertTrue(model.canRead(23))
        func name(_ plain: String) throws -> String { try ChatContentCrypto.encryptFilename(plain, key: ChatContentCrypto.decodeBase64(fixture.channelKey)) }
        let notes = try post(5, name: name("notes.txt"), size: 60, channel: 23), sheet = try post(6, name: name("table.xlsx"), size: 60, channel: 23)
        let picture = try post(7, name: name("picture.png"), size: 60, image: true, channel: 23)
        XCTAssertFalse(model.canPreviewDocument(notes)); XCTAssertTrue(model.canPreviewCollectionDocument(notes))
        XCTAssertFalse(model.canPreviewCollectionDocument(sheet), "Quick Look would need the file on disk")
        XCTAssertFalse(model.canReadSearchImage(picture)); XCTAssertTrue(model.canReadCollectionImage(picture))
        let owner = UUID()
        model.openCollectionDocument(notes, owner: owner)
        XCTAssertEqual(model.documentPreviewPost?.id, 5); XCTAssertEqual(model.collectionDocumentOwner, owner)
        model.channels = model.channels
        XCTAssertEqual(model.documentPreviewPost?.id, 5, "An ordinary channel update keeps it open")
        model.closeDocumentPreview()
        XCTAssertFalse(model.canPreviewDocument(notes))
        model.openSearchImage(picture, context: [picture], owner: owner)
        XCTAssertNil(model.imageViewerPost, "Search keeps its own rule")
        model.openSearchImage(picture, context: [picture], owner: owner, inCollection: true)
        XCTAssertEqual(model.imageViewerPost?.id, 7)
        model.channels = model.channels
        XCTAssertEqual(model.imageViewerPost?.id, 7)
        model.lockEncryption(reload: false)
        XCTAssertNil(model.imageViewerPost); XCTAssertFalse(model.canReadCollectionImage(picture)); XCTAssertFalse(model.canPreviewCollectionDocument(notes))
    }

    func testAListFinishesLoadingWhileMessagesKeepArriving() async throws {
        let store = NativeConversationLibraryStore(), rows = [try post(1), try post(2)]
        var reads = 0, waiting: CheckedContinuation<ChatSearchPage, Never>?
        store.load(kind: .files, query: "", channelID: 93, accountGeneration: 7) { _, _, _ in
            reads += 1
            if reads == 1 { return await withCheckedContinuation { waiting = $0 } }
            return .init(search_results: rows, total: rows.count)
        }
        try await settle("The first page is read") { waiting != nil }
        for id in Int64(50)...55 { store.receive(.init(accountGeneration: 7, channelID: 93, postID: id, state: .invalidated)) }
        waiting?.resume(returning: .init(search_results: rows, total: rows.count))
        try await settle("The first page is shown") { !store.posts.isEmpty }
        XCTAssertEqual(reads, 1); XCTAssertTrue(store.loading, "One more read follows for what arrived meanwhile")
        store.receive(.init(accountGeneration: 7, channelID: 93, postID: 56, state: .invalidated))
        try await settle("The list settles") { !store.loading }
        XCTAssertEqual(reads, 2); XCTAssertEqual(store.posts.count, 2)
        store.receive(.init(accountGeneration: 7, channelID: 93, postID: 1, state: .invalidated))
        XCTAssertTrue(store.loading, "A message in the list is read again at once")
        store.clear()
    }

    // MARK: Viewers

    func testAFormInAPDFTakesNoTextItWouldLose() throws {
        let page = PDFPage()
        let field = PDFAnnotation(bounds: .init(x: 20, y: 20, width: 100, height: 20), forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        let link = PDFAnnotation(bounds: .init(x: 20, y: 60, width: 100, height: 20), forType: .link, withProperties: nil)
        page.addAnnotation(field); page.addAnnotation(link)
        NativePDFDocumentView.lockForms(on: page)
        XCTAssertTrue(field.isReadOnly); XCTAssertFalse(link.isReadOnly)
    }

    func testEscapeInTheTextClosesTheSearchBeforeTheDocument() async throws {
        var searching = false
        let host = NSHostingView(rootView: NativeTextDocumentView(text: "One line\nAnother line", wrap: true, findRequest: 0,
                                                                  searching: Binding(get: { searching }, set: { searching = $0 })))
        host.frame = .init(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = host; host.layoutSubtreeIfNeeded()
        func find<V: NSView>(_ view: NSView, _ type: V.Type) -> V? { view as? V ?? view.subviews.lazy.compactMap { find($0, type) }.first }
        let scroll = try XCTUnwrap(find(host, NativeTextReaderScrollView.self)), text = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertFalse(scroll.closeFindBar())
        let show = NSMenuItem(); show.tag = NSTextFinder.Action.showFindInterface.rawValue
        text.performTextFinderAction(show)
        try await settle("The search is reported") { searching }
        text.cancelOperation(nil)
        try await settle("Escape closed the search") { !searching }
        XCTAssertFalse(scroll.isFindBarVisible)
        window.contentView = nil; window.close()
    }

    func testPDFLinksOpenWebsitesAndOneAddressOnly() throws {
        func destination(_ text: String) throws -> String? { NativePDFLinks.destination(try XCTUnwrap(URL(string: text)))?.absoluteString }
        XCTAssertEqual(try destination("https://example.test/page"), "https://example.test/page")
        XCTAssertEqual(try destination("mailto:someone@example.test?subject=Hello&bcc=other@example.test"), "mailto:someone@example.test")
        for refused in ["mailto:one@example.test,two@example.test", "mailto:one@example.test%0Abcc:two@example.test", "mailto:nobody", "mailto:@example.test", "file:///etc/hosts", "tel:123456", "line://example"] {
            XCTAssertNil(try destination(refused), refused)
        }
    }

    func testVideoPageLinksOpenWithoutWhatThePlayerAdds() throws {
        func destination(_ text: String) throws -> String? { NativeYouTubePlayerPolicy.externalDestination(try XCTUnwrap(URL(string: text)))?.absoluteString }
        XCTAssertEqual(try destination("https://www.youtube.com/watch?v=M7lc1UVf-VE&embeds_referring_euri=https%3A%2F%2Fexample.test%2F&feature=emb_logo"), "https://www.youtube.com/watch?v=M7lc1UVf-VE")
        XCTAssertEqual(try destination("https://youtu.be/M7lc1UVf-VE"), "https://youtu.be/M7lc1UVf-VE")
        for refused in ["http://www.youtube.com/watch?v=1", "https://www.youtube.com.example.test/", "https://user@www.youtube.com/", "https://example.test/", "file:///tmp/a"] {
            XCTAssertNil(try destination(refused), refused)
        }
    }

    func testFileKindsLookPastDatesAndTelevisionRecordings() throws {
        func file(_ type: String?, _ size: Int = 100) throws -> ChatFileProperties {
            var object: [String: Any] = ["size": size]; if let type { object["type"] = type }
            return try JSONDecoder().decode(ChatFileProperties.self, from: JSONSerialization.data(withJSONObject: object))
        }
        XCTAssertEqual(NativeDocumentKind.forAttachment(try file("pdf"), filename: "Scan 2026.12.24"), .pdf)
        XCTAssertNil(NativeDocumentKind.forAttachment(try file(nil), filename: "Scan 2026.12.24"))
        XCTAssertNil(NativeDocumentKind.forAttachment(try file("pdf"), filename: "Archive.unknown"))
        XCTAssertEqual(NativeDocumentKind.forAttachment(try file(nil), filename: "index.ts"), .text)
        XCTAssertNil(NativeDocumentKind.forAttachment(try file("video/mp2t"), filename: "Recording.ts"))
        XCTAssertNil(NativeDocumentKind.forAttachment(try file(nil, 50_000_000), filename: "Recording.TS"))
        XCTAssertEqual(NativeFileAttachmentPresentation(filename: "Recording.ts", isImage: false, size: 50_000_000).typeLabel, "TS file")
    }

    func testAFileNameCannotHideItsEnding() async throws {
        let model = try await model()
        XCTAssertEqual(model.attachmentName(try post(name: "report\u{202E}fdp.pkg")), "report_fdp.pkg")
        XCTAssertEqual(model.attachmentName(try post(name: "👩‍💻 é.txt")), "👩‍💻 é.txt")
    }

    // MARK: Pictures

    func testAWebsitePictureOverThePixelLimitIsNotDecoded() async throws {
        func png(_ width: Int, _ height: Int) throws -> Data {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 1,
                                                        hasAlpha: false, isPlanar: false, colorSpaceName: .deviceWhite, bytesPerRow: 0, bitsPerPixel: 0))
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let small = await NativeImagePreview.load(try png(64, 32), maximumPixelSize: 32)
        XCTAssertEqual(small?.size, NSSize(width: 32, height: 16))
        let huge = await NativeImagePreview.load(try png(10_000, 6_500))
        XCTAssertNil(huge)
        let nothing = await NativeImagePreview.load(Data("No picture".utf8))
        XCTAssertNil(nothing)
    }

    func testALargePhonePhotoKeepsItsSize() throws {
        let size = try JSONDecoder().decode(ChatPreviewImageDimensions.self, from: Data(#"{"width":8064,"height":6048}"#.utf8))
        XCTAssertEqual(size.width, 8064)
    }

    func testTheServersFileLimitIsKnownInBytes() {
        XCTAssertNil(ChatNASUploadPolicy(allow_ds_upload: true, file_size_limit: 0).byteLimit)
        XCTAssertNil(ChatNASUploadPolicy(allow_ds_upload: true, file_size_limit: .max).byteLimit)
        XCTAssertEqual(ChatNASUploadPolicy(allow_ds_upload: true, file_size_limit: 2).byteLimit, 2_097_152)
    }
}

private struct SwarmDownloadsKeys: Decodable {
    let password, publicKey, wrappedPrivateKey, wrappedChannelKey, channelKey: String
    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ChatCrypto", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

/// Answers every file request with `payload`. Nothing reaches a network.
private final class SwarmDownloadsServer: URLProtocol, @unchecked Sendable {
    static var payload = Data(), refuses = false, holds = false, ranges = false
    static var keys: [String: String]?
    static var onFile: (() -> Void)?
    /// A player asks for several parts at the same time.
    static var held: [SwarmDownloadsServer] = []
    static let lock = NSLock()
    static var isHolding: Bool { lock.withLock { !held.isEmpty } }
    static func reset() { payload = Data("Synthetic file. No private data.\n".utf8); refuses = false; holds = false; ranges = false; onFile = nil; keys = nil; lock.withLock { held = [] } }
    static func release() {
        let waiting = lock.withLock { () -> [SwarmDownloadsServer] in defer { held = []; holds = false }; return held }
        for request in waiting { request.sendFile() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.withLock { Self.held.removeAll { $0 === self } } }
    override func startLoading() {
        guard request.url?.host == "swarm-downloads.invalid" else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        switch request.url!.lastPathComponent {
        case "SYNO.API.Info":
            var apis = ["SYNO.Chat.Post": 8, "SYNO.Chat.Post.File": 2]
            if Self.keys != nil { apis["SYNO.Chat.User"] = 3; apis["SYNO.Chat.Channel"] = 5 }
            answer(["success": true, "data": apis.mapValues { ["path": "entry.cgi", "minVersion": 1, "maxVersion": $0, "requestFormat": "JSON"] as [String: Any] }])
        case "SYNO.Chat.Post.File":
            Self.onFile?()
            let waits = Self.lock.withLock { () -> Bool in if Self.holds { Self.held.append(self) }; return Self.holds }
            if !waits { sendFile() }
        case "SYNO.Chat.User":
            answer(["success": true, "data": ["users": [["user_id": 10, "username": "synthetic", "dsm_uid": 1000, "nickname": "Synthetic", "type": "human", "human_type": "dsm",
                                                          "user_props": ["key_pair": Self.keys ?? [:]]] as [String: Any]]]])
        case "SYNO.Chat.Channel":
            answer(["success": true, "data": ["channels": [["channel_id": 93, "name": "Synthetic", "type": "private", "encrypted": false, "unread": 0, "is_joined": true] as [String: Any]]]])
        default: answer(["success": false, "error": ["code": 102]])
        }
    }
    private func answer(_ value: [String: Any]) { finish(try! JSONSerialization.data(withJSONObject: value), ["Content-Type": "application/json"]) }
    private func sendFile() {
        if Self.refuses { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
        var bytes = Self.payload, status = 200
        var headers = ["Content-Type": "application/octet-stream", "Content-Disposition": "attachment; filename=synthetic"]
        if Self.ranges, let raw = request.value(forHTTPHeaderField: "Range"), raw.hasPrefix("bytes=") {
            let bounds = raw.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            if bounds.count == 2, bounds[0] <= bounds[1], bounds[1] < bytes.count {
                headers["Content-Range"] = "bytes \(bounds[0])-\(bounds[1])/\(bytes.count)"
                bytes = bytes.subdata(in: bounds[0]..<(bounds[1] + 1)); status = 206
            }
        }
        headers["Content-Length"] = String(bytes.count)
        finish(bytes, headers, status)
    }
    private func finish(_ data: Data, _ headers: [String: String], _ status: Int = 200) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
}
