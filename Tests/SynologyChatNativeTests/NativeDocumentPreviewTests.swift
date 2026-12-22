import AppKit
import PDFKit
import Vision
import SwiftUI
import AVFoundation
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeDocumentPreviewTests:XCTestCase {
    private func post(_ id:Int64 = 1,name:String = "synthetic.txt",size:Int = 100,channel:Int64 = 93,thread:Int64 = 0) throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self,from:JSONSerialization.data(withJSONObject:[
            "post_id":id,"channel_id":channel,"creator_id":10,"thread_id":thread,"message":"Synthetic document",
            "create_at":1000,"type":"file","file_props":["name":name,"size":size,"is_image":false]]))
    }
    private func model() async throws -> NativeChatPreviewModel {
        func network()->URLSession { let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [DocumentPreviewStub.self];return URLSession(configuration:config) }
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://synthetic.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:network(),makeAttachmentNetwork:network)
        try await api.discover()
        let model = NativeChatPreviewModel(client:api,restoreNotificationPreference:false)
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0}"#.utf8))]
        model.selection = 93;model.connected = true;model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    override func tearDown() { DocumentPreviewStub.supportsRanges = false;DocumentPreviewStub.onRequest = nil;DocumentPreviewStub.onStop = nil;DocumentPreviewStub.stall = false;DocumentPreviewStub.attachmentHeader = true;super.tearDown() }
    private func silentAudio() -> Data {
        let wave = NativeSyntheticMedia.wave()
        return Data(wave.prefix(44)) + Data(repeating: 0, count: wave.count - 44)
    }
    func testInlineAudioKeepsReadingVisibleAndExpandsTheSamePlayer() async throws {
        DocumentPreviewStub.payload = silentAudio(); DocumentPreviewStub.supportsRanges = true
        let model = try await model(), target = try post(name: "synthetic.wav", size: DocumentPreviewStub.payload.count)
        model.posts = [target]; model.updateReadingVisibility(active: true, atBottom: true)
        XCTAssertEqual(model.notificationVisibleLocation?.channelID, 93)
        let owner = UUID(); model.openInlineAudio(target, ownerID: owner); await model.documentPreviewTask?.value
        XCTAssertNil(model.documentPreviewError); XCTAssertFalse(model.documentPreviewIsPresented)
        XCTAssertTrue(model.ownsInlineAudio(postID: target.id, ownerID: owner))
        XCTAssertEqual(model.notificationVisibleLocation?.channelID, 93)
        guard case .media(let original) = model.documentPreviewContent else { return XCTFail() }
        original.setVolume(0); let item = original.player.currentItem
        model.expandInlineAudio()
        guard case .media(let expanded) = model.documentPreviewContent else { return XCTFail() }
        XCTAssertTrue(original === expanded); XCTAssertTrue(expanded.player.currentItem === item)
        XCTAssertTrue(model.documentPreviewIsPresented); XCTAssertNil(model.inlineAudioOwnerID)
        XCTAssertNil(model.notificationVisibleLocation); XCTAssertNil(model.documentPreviewTask)
        model.closeDocumentPreview(); XCTAssertNil(original.player.currentItem)
        XCTAssertNil(model.inlineAudioPostID); XCTAssertFalse(model.documentPreviewInlineAudio)
    }
    func testTwoMountedRecordingCardsOwnIndependentPlayers() async throws {
        DocumentPreviewStub.payload = silentAudio(); DocumentPreviewStub.supportsRanges = true
        let model = try await model(), one = try post(1, name: "one.wav", size: DocumentPreviewStub.payload.count)
        let two = try post(2, name: "two.wav", size: DocumentPreviewStub.payload.count)
        let firstOwner = UUID(), nextOwner = UUID(), secondOwner = UUID()
        model.openInlineAudio(one, ownerID: firstOwner); await model.documentPreviewTask?.value
        guard case .media(let first) = model.documentPreviewContent else { return XCTFail() }
        model.openInlineAudio(one, ownerID: nextOwner)
        model.closeInlineAudio(postID: one.id, ownerID: firstOwner)
        XCTAssertNotNil(first.player.currentItem); XCTAssertTrue(model.ownsInlineAudio(postID: one.id, ownerID: nextOwner))
        model.openInlineAudio(two, ownerID: secondOwner); await model.documentPreviewTask?.value
        guard case .media(let second) = model.documentPreviewContent else { return XCTFail() }
        XCTAssertNotNil(first.player.currentItem)
        let firstSession = try XCTUnwrap(model.inlineRecording(postID: one.id, ownerID: nextOwner))
        XCTAssertNotNil(model.inlineRecording(postID: two.id, ownerID: secondOwner))
        first.setVolume(0.25)
        XCTAssertEqual(second.player.volume, 1)
        model.expandInlineAudio(firstSession)
        guard case .media(let expanded) = model.documentPreviewContent else { return XCTFail("Missing expanded player") }
        XCTAssertTrue(expanded === first)
        XCTAssertTrue(model.documentPreviewIsPresented)
        model.closeDocumentPreview()
        XCTAssertNil(first.player.currentItem)
        model.closeInlineAudio(postID: one.id, ownerID: nextOwner)
        XCTAssertNotNil(second.player.currentItem)
        model.closeInlineAudio(postID: two.id, ownerID: secondOwner)
        XCTAssertNil(second.player.currentItem); XCTAssertNil(model.inlineAudioOwnerID)
    }
    func testConcurrentInlineLoadsSettleOnTheirOwnCardsAndAChangedAttachmentRetiresOnlyItsPlayer() async throws {
        DocumentPreviewStub.payload = silentAudio()
        DocumentPreviewStub.supportsRanges = true
        let model = try await model()
        let size = DocumentPreviewStub.payload.count
        let one = try post(1, name: "one.wav", size: size)
        let two = try post(2, name: "two.wav", size: size)
        let firstOwner = UUID(), secondOwner = UUID()
        model.posts = [one, two]
        model.openInlineAudio(one, ownerID: firstOwner)
        let firstLoad = model.documentPreviewTask
        model.openInlineAudio(two, ownerID: secondOwner)
        let secondLoad = model.documentPreviewTask
        await firstLoad?.value
        await secondLoad?.value

        let first = try XCTUnwrap(model.inlineRecording(postID: one.id, ownerID: firstOwner))
        let second = try XCTUnwrap(model.inlineRecording(postID: two.id, ownerID: secondOwner))
        guard case .media(let firstPlayer) = first.content, case .media(let secondPlayer) = second.content else {
            return XCTFail("Both loads should install their own player")
        }
        XCTAssertFalse(first.loading)
        XCTAssertFalse(second.loading)
        model.posts = [try post(1, name: "replacement.wav", size: size), two]
        XCTAssertNil(firstPlayer.player.currentItem)
        XCTAssertNil(model.inlineRecording(postID: one.id, ownerID: firstOwner))
        XCTAssertNotNil(secondPlayer.player.currentItem)
        XCTAssertTrue(model.inlineRecording(postID: two.id, ownerID: secondOwner) === second)
    }

    func testReturningToARecordingRestoresItsOwnPositionVolumeAndSpeed() async throws {
        DocumentPreviewStub.payload = silentAudio()
        let model = try await model(), bytes = DocumentPreviewStub.payload.count
        let first = try post(1, name: "first.wav", size: bytes), second = try post(2, name: "second.wav", size: bytes)
        model.posts = [first, second]
        let firstOwner = UUID()
        model.openInlineAudio(first, ownerID: firstOwner)
        await model.documentPreviewTask?.value
        guard case .media(let original) = model.documentPreviewContent else { return XCTFail("First recording did not open") }
        original.player.pause()
        original.setVolume(0.35)
        original.setRate(1.5)
        original.seek(to: 1.25)

        model.closeInlineAudio(postID: first.id, ownerID: firstOwner)
        model.openInlineAudio(second)
        await model.documentPreviewTask?.value
        guard case .media(let other) = model.documentPreviewContent else { return XCTFail("Second recording did not open") }
        XCTAssertNil(original.player.currentItem)
        XCTAssertEqual(other.volume, 1)
        let source = try XCTUnwrap(model.recordingIdentity(for: first))
        let saved = try XCTUnwrap(model.savedRecording(source))
        XCTAssertEqual(saved.state.position, 1.25, accuracy: 0.03)
        XCTAssertEqual(saved.state.volume.level, 0.35)
        XCTAssertEqual(saved.state.speed, 1.5)

        model.openInlineAudio(first)
        await model.documentPreviewTask?.value
        guard case .media(let resumed) = model.documentPreviewContent else { return XCTFail("First recording did not resume") }
        XCTAssertNotNil(other.player.currentItem)
        XCTAssertGreaterThanOrEqual(resumed.time, 1.22)
        XCTAssertEqual(resumed.player.volume, 0.35)
        XCTAssertEqual(resumed.player.defaultRate, 1.5)
        model.closeDocumentPreview()
        XCTAssertNil(model.savedRecording(source))
    }

    func testRememberedRecordingIsScopedToTheAttachmentAndConversation() async throws {
        DocumentPreviewStub.payload = silentAudio()
        let model = try await model(), bytes = DocumentPreviewStub.payload.count, owner = UUID()
        let first = try post(1, name: "first.wav", size: bytes)
        let replacement = try post(1, name: "replacement.wav", size: bytes)
        model.posts = [first]
        model.openInlineAudio(first, ownerID: owner)
        await model.documentPreviewTask?.value
        guard case .media(let player) = model.documentPreviewContent else { return XCTFail("Recording did not open") }
        player.setVolume(0.35)
        let source = try XCTUnwrap(model.recordingIdentity(for: first))
        model.closeInlineAudio(postID: first.id, ownerID: owner)
        XCTAssertNotNil(model.savedRecording(source))
        model.posts = [replacement]
        XCTAssertNil(model.savedRecording(model.recordingIdentity(for: replacement)))
        model.selection = nil
        XCTAssertNil(model.savedRecording(source))
    }

    func testInlineAudioRetryPreservesInlineModeAndCardOwner() async throws {
        let bytes = silentAudio(); DocumentPreviewStub.payload = Data("{}".utf8)
        DocumentPreviewStub.supportsRanges = true; DocumentPreviewStub.attachmentHeader = false
        let model = try await model(), target = try post(name: "synthetic.wav", size: bytes.count), owner = UUID()
        model.openInlineAudio(target, ownerID: owner); await model.documentPreviewTask?.value
        XCTAssertNotNil(model.documentPreviewError); XCTAssertFalse(model.documentPreviewIsPresented)
        DocumentPreviewStub.payload = bytes; DocumentPreviewStub.attachmentHeader = true
        model.retryDocumentPreview(); await model.documentPreviewTask?.value
        XCTAssertNil(model.documentPreviewError); XCTAssertFalse(model.documentPreviewIsPresented)
        XCTAssertTrue(model.ownsInlineAudio(postID: target.id, ownerID: owner))
        guard case .media = model.documentPreviewContent else { return XCTFail() }
        model.closeDocumentPreview()
    }
    func testVolumeChosenBeforePlaySurvivesInitialLoadFailureAndRetry() async throws {
        let bytes = silentAudio(), owner = UUID()
        let model = try await model()
        let post = try post(name: "incoming.wav", size: bytes.count)
        var preference = NativeAudioVolume()
        preference.set(0.35)
        preference.toggleMute()
        DocumentPreviewStub.payload = Data("{}".utf8)
        DocumentPreviewStub.supportsRanges = true
        DocumentPreviewStub.attachmentHeader = false

        model.openInlineAudio(post, ownerID: owner, initialVolume: preference)
        await model.documentPreviewTask?.value
        XCTAssertNotNil(model.documentPreviewError)
        var replacement = preference
        replacement.set(0.2)
        model.setPendingAudioVolume(replacement, postID: post.id, ownerID: UUID())
        XCTAssertEqual(model.pendingAudioVolume, preference)
        replacement.toggleMute()
        model.setPendingAudioVolume(replacement, postID: post.id, ownerID: owner)
        DocumentPreviewStub.payload = bytes
        DocumentPreviewStub.attachmentHeader = true
        model.retryDocumentPreview()
        await model.documentPreviewTask?.value
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail("Missing recording") }
        XCTAssertEqual(playback.player.volume, 0)
        playback.toggleMute()
        XCTAssertEqual(playback.player.volume, 0.2)
        preference.set(0.4)
        model.openInlineAudio(post, ownerID: UUID(), initialVolume: preference)
        XCTAssertEqual(playback.player.volume, 0.4)
    }

    func testUnmuteRestoresSelectedVolumeAcrossCardOwnershipAndPlaybackRetry() async throws {
        DocumentPreviewStub.payload = silentAudio()
        let model = try await model()
        let file = try post(name: "quiet.wav", size: DocumentPreviewStub.payload.count)
        model.openInlineAudio(file, ownerID: UUID())
        defer { model.closeDocumentPreview() }
        await model.documentPreviewTask?.value
        guard case .media(let original) = model.documentPreviewContent else { return XCTFail("Missing original audio") }
        original.setVolume(0.25)
        original.toggleMute()
        model.openInlineAudio(file, ownerID: UUID())
        XCTAssertEqual(original.player.volume, 0)
        original.toggleMute()
        XCTAssertEqual(original.player.volume, 0.25)

        original.setVolume(0.4)
        original.setVolume(0)
        model.retryDocumentPreview()
        await model.documentPreviewTask?.value
        guard case .media(let recovered) = model.documentPreviewContent else { return XCTFail("Missing retried audio") }
        XCTAssertFalse(recovered === original)
        XCTAssertEqual(recovered.player.volume, 0)
        recovered.toggleMute()
        XCTAssertEqual(recovered.player.volume, 0.4)

        let another = try post(2, name: "fresh.wav", size: DocumentPreviewStub.payload.count)
        model.openInlineAudio(another, ownerID: UUID())
        await model.documentPreviewTask?.value
        guard case .media(let fresh) = model.documentPreviewContent else { return XCTFail("Missing new audio") }
        fresh.toggleMute()
        fresh.toggleMute()
        XCTAssertEqual(fresh.player.volume, 1)
    }
    func testInlineAudioRefusesVideoAndUnreadableChannelBeforeNetwork() async throws {
        let model = try await model(); var requests = 0
        DocumentPreviewStub.onRequest = { _ in requests += 1 }
        model.openInlineAudio(try post(name: "video.mp4"))
        model.openInlineAudio(try post(name: "audio.wav", channel: 94))
        XCTAssertEqual(requests, 0); XCTAssertNil(model.documentPreviewPost); XCTAssertNil(model.inlineAudioOwnerID)
    }
    func testInlineAudioLoadingCancellationPreservesReadingAndDoesNotFallBack() async throws {
        DocumentPreviewStub.payload = silentAudio(); DocumentPreviewStub.supportsRanges = true
        let model = try await model(), target = try post(name: "synthetic.wav", size: DocumentPreviewStub.payload.count), owner = UUID()
        model.posts = [target]; model.updateReadingVisibility(active: true, atBottom: true)
        let started = expectation(description: "Inline range started"), stopped = expectation(description: "Inline range cancelled")
        started.assertForOverFulfill = false; stopped.assertForOverFulfill = false
        let completed = expectation(description: "Inline setup retired")
        DocumentPreviewStub.stall = true
        DocumentPreviewStub.onRequest = { request in XCTAssertNotNil(request.value(forHTTPHeaderField: "Range")); started.fulfill() }
        DocumentPreviewStub.onStop = { stopped.fulfill() }
        model.openInlineAudio(target, ownerID: owner)
        let task = model.documentPreviewTask; Task { await task?.value; completed.fulfill() }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(model.notificationVisibleLocation?.channelID, 93)
        model.closeInlineAudio(postID: target.id, ownerID: owner)
        await fulfillment(of: [stopped, completed], timeout: 3)
        XCTAssertEqual(model.notificationVisibleLocation?.channelID, 93)
        XCTAssertNil(model.documentPreviewError); XCTAssertNil(model.inlineAudioOwnerID)
    }
    func testInlineAudioPreservesThreadReadingAndStopsWhenThreadCloses() async throws {
        DocumentPreviewStub.payload = silentAudio(); DocumentPreviewStub.supportsRanges = true
        let model = try await model(), root = try post(50), reply = try post(101, name: "reply.wav", size: DocumentPreviewStub.payload.count, thread: 50)
        model.threadRoot = root; model.replies = [reply]
        model.updateThreadReadingVisibility(active: true, atBottom: true)
        XCTAssertEqual(model.notificationVisibleLocation?.threadID, 50)
        model.openInlineAudio(reply, ownerID: UUID()); await model.documentPreviewTask?.value
        XCTAssertFalse(model.documentPreviewIsPresented); XCTAssertEqual(model.notificationVisibleLocation?.threadID, 50)
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail() }
        model.closeThread(); XCTAssertNil(playback.player.currentItem); XCTAssertNil(model.inlineAudioPostID)
    }
    func testInlineAudioContextRetirementClearsPlayerAndOwner() async throws {
        for action in 0..<4 {
            DocumentPreviewStub.payload = silentAudio(); DocumentPreviewStub.supportsRanges = true
            let model = try await model(), target = try post(name: "audio.wav", size: DocumentPreviewStub.payload.count)
            model.openInlineAudio(target, ownerID: UUID()); await model.documentPreviewTask?.value
            guard case .media(let playback) = model.documentPreviewContent else { return XCTFail() }
            let second = try post(2, name: "second.wav", size: DocumentPreviewStub.payload.count)
            model.openInlineAudio(second, ownerID: UUID())
            await model.documentPreviewTask?.value
            guard case .media(let other) = model.documentPreviewContent else { return XCTFail() }
            switch action {
            case 0: model.selection = 94
            case 1: model.channels = []
            case 2: model.lockEncryption(reload: false)
            default: model.signOutLocally()
            }
            XCTAssertNil(other.player.currentItem)
            XCTAssertNil(playback.player.currentItem); XCTAssertNil(model.inlineAudioOwnerID)
            XCTAssertNil(model.inlineAudioPostID); XCTAssertFalse(model.documentPreviewIsPresented)
        }
    }
    func testTextDecodingPreservesLiteralHTMLUnicodeAndBOMs() throws {
        for encoding in [String.Encoding.utf8,.utf16LittleEndian,.utf16BigEndian] {
            let value = "<script>alert(1)</script> Peter 👋\nsecond line"
            var data = try XCTUnwrap(value.data(using:encoding))
            if encoding == .utf16LittleEndian { data = Data([0xff,0xfe])+data }
            if encoding == .utf16BigEndian { data = Data([0xfe,0xff])+data }
            guard case .text(let decoded) = try NativeDocumentContent.decode(data,kind:.text) else { return XCTFail() }
            XCTAssertEqual(decoded,value)
        }
        guard case .text(let decoded) = try NativeDocumentContent.decode(Data([0xef,0xbb,0xbf])+Data("BOM".utf8),kind:.text) else { return XCTFail() }
        XCTAssertEqual(decoded,"BOM")
    }
    func testBinaryMalformedAndOversizeContentFailsWithoutExtensionGuessing() throws {
        for bytes in [Data([0,1,2]),Data([0xff,0,0xff]),Data(repeating:65,count:NativeDocumentKind.text.limit+1)] {
            XCTAssertThrowsError(try NativeDocumentContent.decode(bytes,kind:.text))
        }
        XCTAssertThrowsError(try NativeDocumentContent.decode(Data("%PDF-invalid".utf8),kind:.pdf))
        XCTAssertNil(NativeDocumentKind.forFilename("payload.exe"));XCTAssertEqual(NativeDocumentKind.forFilename("slides.pptx"),.quickLook)
        XCTAssertEqual(NativeDocumentKind.forFilename("README.TXT"),.text)
    }
    func testFindInConversationAndArchivedPDFViewers() async throws {
        let chat = try await model()
        DocumentPreviewStub.payload = try NativeSyntheticDocument.data()
        let file = try post(name: "Synthetic.pdf", size: DocumentPreviewStub.payload.count)
        chat.openDocumentPreview(file)
        await chat.documentPreviewTask?.value
        try await checkFind(in: NativeDocumentPreview(model: chat))

        let archived = try await NativeEncryptedArchiveUIFixture.makeModel()
        defer { archived.signOutLocally() }
        let name = "Synthetic encrypted archive"
        let periods = try await archived.loadArchives(kind: .private, name: name)
        let period = try XCTUnwrap(periods.first)
        try archived.unlockEncryption(password: NativeEncryptedArchiveUIFixture.syntheticPassword)
        let rows = try await archived.loadArchivePosts(kind: .private, name: name, archive: period)
        let pdf = try XCTUnwrap(rows.first { $0.id == 13 })
        try await checkFind(in: NativeArchiveAttachmentView(model: archived, kind: .private, name: name,
            archive: period, post: pdf, context: rows, rootID: nil, hasOlder: false, hasNewer: false,
            loadPage: { _, _ in nil }, showMessage: { _ in }))
    }

    private func descendant<T: NSView>(_ root: NSView, of type: T.Type) -> T? {
        if let found = root as? T { return found }
        return root.subviews.lazy.compactMap { self.descendant($0, of: type) }.first
    }
    private func waitUntil(in host: NSView, _ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func checkFind<V: View>(in preview: V) async throws {
        let parent = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1100, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.alphaValue = 0
        parent.contentView = NSHostingView(rootView: Color.clear.sheet(isPresented: .constant(true)) { preview })
        parent.orderBack(nil)
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.contentView = nil
            parent.close()
        }
        for _ in 0..<100 where parent.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        let window = try XCTUnwrap(parent.attachedSheet), host = try XCTUnwrap(window.contentView)
        window.alphaValue = 0
        XCTAssertTrue(window.styleMask.contains(.resizable))
        if #available(macOS 15, *) {
            XCTAssertEqual(window.contentMinSize, CGSize(width: 660, height: 520))
            XCTAssertEqual(window.contentMaxSize, CGSize(width: 1100, height: 800))
        }
        window.setContentSize(NSSize(width: 900, height: 650))
        func shortcut(_ keyCode: CGKeyCode, backwards: Bool = false) throws {
            let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
            key.flags = backwards ? [.maskCommand, .maskShift] : [.maskCommand]
            XCTAssertTrue(host.performKeyEquivalent(with: try XCTUnwrap(NSEvent(cgEvent: key))))
        }
        func zoomShortcut(_ character: String, code: UInt16, shift: Bool = false) throws -> Bool {
            let modifiers: NSEvent.ModifierFlags = shift ? [.control, .command, .shift] : [.control, .command]
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
            return window.performKeyEquivalent(with: event)
        }
        try await waitUntil(in: host) { descendant(host, of: PDFView.self)?.document != nil }
        let viewer = try XCTUnwrap(descendant(host, of: PDFView.self))
        let pdf = try XCTUnwrap(viewer.document)
        func pageKey(forward: Bool) throws {
            let character = forward ? "\u{f72d}" : "\u{f72c}"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: forward ? 121 : 116))
            window.sendEvent(event)
        }
        func checkKeyboardPaging(_ phase: String) async throws {
            viewer.autoScales = true
            try await waitUntil(in: host) { window.firstResponder === viewer }
            XCTAssertTrue(window.firstResponder === viewer, phase)
            try pageKey(forward: true)
            try await waitUntil(in: host) { viewer.currentPage === pdf.page(at: 1) }
            XCTAssertTrue(viewer.currentPage === pdf.page(at: 1), "\(phase) Page Down with \(String(describing: window.firstResponder))")
            try pageKey(forward: false)
            try await waitUntil(in: host) { viewer.currentPage === pdf.page(at: 0) }
            XCTAssertTrue(viewer.currentPage === pdf.page(at: 0))
        }
        try await checkKeyboardPaging("Opening")
        viewer.autoScales = false
        viewer.scaleFactor = 1.65
        XCTAssertTrue(try zoomShortcut("1", code: 18))
        XCTAssertEqual(viewer.scaleFactor, 1, accuracy: 0.001)
        XCTAssertTrue(try zoomShortcut("=", code: 24))
        let larger = viewer.scaleFactor
        XCTAssertGreaterThan(larger, 1)
        XCTAssertTrue(try zoomShortcut("+", code: 24, shift: true))
        XCTAssertGreaterThan(viewer.scaleFactor, larger)
        XCTAssertTrue(try zoomShortcut("-", code: 27))
        XCTAssertEqual(viewer.scaleFactor, larger, accuracy: 0.001)
        XCTAssertTrue(try zoomShortcut("0", code: 29))
        XCTAssertTrue(viewer.autoScales)
        try shortcut(3) // Command-F
        try await waitUntil(in: host) { descendant(host, of: NSTextField.self) != nil }
        let field = try XCTUnwrap(descendant(host, of: NSTextField.self))
        XCTAssertEqual(field.placeholderString, "Find in PDF")
        try await waitUntil(in: host) { field.currentEditor() != nil }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        try pageKey(forward: true)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(viewer.currentPage === pdf.page(at: 0))
        viewer.autoScales = false
        viewer.scaleFactor = 1.4
        _ = try zoomShortcut("1", code: 18)
        XCTAssertEqual(viewer.scaleFactor, 1.4, accuracy: 0.001)
        editor.insertText("Page", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await waitUntil(in: host) { viewer.currentSelection?.string == "Page" }
        XCTAssertEqual(viewer.currentSelection?.string, "Page")
        for (backwards, page) in [(false, 1), (true, 0)] {
            try shortcut(5, backwards: backwards) // Command-G / Command-Shift-G
            try await waitUntil(in: host) { viewer.currentSelection?.string == "Page" && viewer.currentPage === pdf.page(at: page) }
            XCTAssertEqual(viewer.currentSelection?.string, "Page")
            XCTAssertTrue(viewer.currentPage === pdf.page(at: page))
            XCTAssertEqual(viewer.highlightedSelections?.map(\.string), ["Page"])
            XCTAssertEqual(viewer.scaleFactor, 1.4, accuracy: 0.001)
        }
        try shortcut(3)
        try await waitUntil(in: host) { field.currentEditor() != nil }
        let active = try XCTUnwrap(field.currentEditor() as? NSTextView)
        active.selectAll(nil)
        active.insertText("e", replacementRange: active.selectedRange())
        active.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await waitUntil(in: host) { viewer.currentSelection?.string?.lowercased() == "e" }
        let firstPage = try XCTUnwrap(pdf.page(at: 0))
        let text = try XCTUnwrap(firstPage.string) as NSString
        var start = 0, hit = NSRange()
        for _ in 0..<3 {
            hit = text.range(of: "e", options: .caseInsensitive, range: NSRange(location: start, length: text.length - start))
            guard hit.location != NSNotFound else { return XCTFail("Expected three matches on the first page") }
            start = NSMaxRange(hit)
        }
        let third = try XCTUnwrap(firstPage.selection(for: hit)).bounds(for: firstPage)
        try shortcut(5)
        try shortcut(5)
        try await waitUntil(in: host) { viewer.currentSelection?.bounds(for: firstPage) == third }
        XCTAssertEqual(viewer.currentSelection?.bounds(for: firstPage), third)

        active.selectAll(nil)
        active.insertText("unfindable", replacementRange: active.selectedRange())
        try await waitUntil(in: host) { viewer.currentSelection == nil }
        try shortcut(5)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(viewer.currentSelection)
        XCTAssertTrue(viewer.highlightedSelections?.isEmpty ?? true)
        XCTAssertTrue(viewer.currentPage === pdf.page(at: 0))
        XCTAssertEqual(viewer.scaleFactor, 1.4, accuracy: 0.001)
        active.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await waitUntil(in: host) { descendant(host, of: NSTextField.self) == nil }
        XCTAssertNil(descendant(host, of: NSTextField.self))
        XCTAssertTrue(descendant(host, of: PDFView.self) === viewer)
        XCTAssertTrue(parent.attachedSheet === window)
        try await checkKeyboardPaging("Closing Find")
    }

    func testPDFFindStartsAtVisiblePageMovesBothWaysAndWraps() async throws {
        let document = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
        func find(_ query: String, page: Int, after: NativePDFFind.Match? = nil, backwards: Bool = false) async throws -> NativePDFFind.Match? {
            try await NativePDFFind.next(in: document, query: query, page: page, after: after, backwards: backwards)
        }
        let first = try await find("PREVIEW", page: 1)
        XCTAssertEqual(first?.page, 1)
        XCTAssertEqual(first?.selection.string?.lowercased(), "preview")
        let wrapped = try await find("preview", page: 1, after: first)
        XCTAssertEqual(wrapped?.page, 0)
        let back = try await find("preview", page: 0, after: wrapped, backwards: true)
        XCTAssertEqual(back?.page, 1)
        let unique = try await find("Page 1", page: 1)
        XCTAssertEqual(unique?.page, 0)
        let again = try await find("Page 1", page: 0, after: unique)
        XCTAssertNotNil(again)
        XCTAssertEqual(again?.range, unique?.range)
        let missing = try await find("missing", page: 1)
        XCTAssertNil(missing)
    }

    func testPDFFindMatchesAcrossPrintedLinesInBothDirections() async throws {
        let document = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
        let term = "PREVIEW  Page"
        let first = try await NativePDFFind.next(in: document, query: term, page: 0, after: nil, backwards: false)
        let second = try await NativePDFFind.next(in: document, query: term, page: 0, after: first, backwards: false)
        let back = try await NativePDFFind.next(in: document, query: term, page: 1, after: second, backwards: true)
        XCTAssertEqual(first?.page, 0)
        XCTAssertEqual(second?.page, 1)
        XCTAssertEqual(back?.page, 0)
        for result in [first, second, back] {
            let match = try XCTUnwrap(result)
            let page = try XCTUnwrap(document.page(at: match.page))
            XCTAssertEqual(((page.string ?? "") as NSString).substring(with: match.range), "preview\nPage")
            XCTAssertEqual(match.selection.selectionsByLine().count, 2)
        }
        let acrossPages = try await NativePDFFind.next(in: document, query: "private data. Native", page: 0, after: nil, backwards: false)
        XCTAssertNil(acrossPages)
    }

    func testPDFReaderPaintsAndClearsBothLinesOfAWrappedFindMatch() async throws {
        for rotation in [0, 90] {
            let document = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
            let page = try XCTUnwrap(document.page(at: 0))
            page.rotation = rotation
            let source = try XCTUnwrap(page.string) as NSString
            let range = source.range(of: "preview\nPage")
            guard range.location != NSNotFound else { return XCTFail("Expected the fixture text to span two lines") }
            let match = try XCTUnwrap(page.selection(for: range))
            let command = NativePDFCommand()
            func reader(_ selection: PDFSelection?) -> NativePDFDocumentView {
                NativePDFDocumentView(document: document, command: command, page: .constant(1),
                                      findSelection: selection, showingFind: true, openLink: { _ in })
            }
            let host = NSHostingView(rootView: reader(match))
            let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 740, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = host
            window.orderBack(nil)
            defer { window.contentView = nil; window.close() }
            try await waitUntil(in: host) { descendant(host, of: PDFView.self)?.highlightedSelections?.count == 1 }
            let viewer = try XCTUnwrap(descendant(host, of: PDFView.self))
            let lines = match.selectionsByLine()
            XCTAssertEqual(lines.count, 2)
            func hasOutline(_ line: PDFSelection) -> Bool {
                let rect = viewer.convert(line.bounds(for: page), from: page).insetBy(dx: -4, dy: -4)
                guard let bitmap = viewer.bitmapImageRepForCachingDisplay(in: rect) else { return false }
                viewer.cacheDisplay(in: rect, to: bitmap)
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                    for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                        if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                           color.redComponent > 0.7, color.redComponent - color.greenComponent > 0.14,
                           color.greenComponent - color.blueComponent > 0.18 { return true }
                    }
                }
                return false
            }
            try await waitUntil(in: host) { lines.allSatisfy(hasOutline) }
            XCTAssertTrue(lines.allSatisfy(hasOutline), "Both line outlines at rotation \(rotation)")
            host.rootView = reader(nil)
            try await waitUntil(in: host) { viewer.highlightedSelections == nil && !lines.contains(where: hasOutline) }
            XCTAssertFalse(lines.contains(where: hasOutline))
        }
    }

    func testPDFPhraseRangesKeepUnicodeOffsetsAndLiteralPunctuation() {
        let text = "🙂  x[+]\r\n\tCafé  gap  x[+]\u{a0}Cafe\u{301}" as NSString
        let query = NativePDFFind.Query("X[+] café")
        let full = NSRange(location: 0, length: text.length)
        let first = query.range(in: text as String, within: full, backwards: false)
        let last = query.range(in: text as String, within: full, backwards: true)
        XCTAssertEqual(first, text.range(of: "x[+]\r\n\tCafé"))
        XCTAssertEqual(last, text.range(of: "x[+]\u{a0}Cafe\u{301}"))
        XCTAssertEqual(query.range(in: text as String, within: NSRange(location: NSMaxRange(first), length: text.length - NSMaxRange(first)), backwards: false), last)
        XCTAssertEqual(NativePDFFind.Query("  ").range(in: text as String, within: full, backwards: false), text.range(of: "  "))
    }

    func testPDFFindMovesBetweenHitsOnOnePageAndHonoursCancellation() async throws {
        let document = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
        let first = try await NativePDFFind.next(in: document, query: "e", page: 0, after: nil, backwards: false)
        let next = try await NativePDFFind.next(in: document, query: "e", page: 0, after: first, backwards: false)
        XCTAssertEqual(next?.page, 0)
        XCTAssertGreaterThan(try XCTUnwrap(next).range.location, try XCTUnwrap(first).range.location)
        let previous = try await NativePDFFind.next(in: document, query: "e", page: 0, after: next, backwards: true)
        XCTAssertEqual(previous?.range, first?.range)
        let search = Task { try await NativePDFFind.next(in: document, query: "missing", page: 0, after: nil, backwards: false) }
        search.cancel()
        do { _ = try await search.value; XCTFail("Cancelled search finished") } catch is CancellationError {}
    }

    func testPDFControlsAndSearchableReaderDoNotRetainAClosedPDF() {
        weak var released: PDFDocument?
        let controls = autoreleasepool {
            let document = PDFDocument()
            released = document
            let jump = NativePDFCommand(action: .goToPage(1), targetDocument: document)
            let paging = NativePDFControls(document: document, command: .constant(jump), page: 1, findRequest: .constant(0))
            let reader = NativeSearchablePDF(document: document, command: jump, page: .constant(1), findRequest: 0, openLink: { _ in })
            return (NativePDFPagePicker(document: document, page: 1, command: .constant(jump)), jump, paging, reader)
        }
        withExtendedLifetime(controls) {
            XCTAssertNil(released)
            XCTAssertNil(controls.1.targetDocument)
            XCTAssertNil(controls.2.document)
        }
    }

    func testOpeningPDFKeepsAnActiveTextFieldAndItsSelection() throws {
        let document = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 480))
        let field = NSTextField(frame: NSRect(x: 10, y: 440, width: 200, height: 25))
        field.stringValue = "Quarterly review"
        container.addSubview(field)
        let window = NSWindow(contentRect: container.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        field.selectText(nil)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let selection = NSRange(location: 0, length: 9)
        editor.setSelectedRange(selection)

        let host = NSHostingView(rootView: NativePDFDocumentView(document: document, command: .init(),
            page: .constant(1), openLink: { _ in }))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 420)
        container.addSubview(host)
        host.layoutSubtreeIfNeeded()
        func reader(in view: NSView) -> PDFView? {
            (view as? PDFView) ?? view.subviews.lazy.compactMap(reader).first
        }
        XCTAssertTrue(reader(in: host)?.document === document)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), selection)
    }

    func testPageJumpSupersedesPendingFindAndKeepsTheQuery() async throws {
        let document = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
        var page = 1
        let currentPage = Binding(get: { page }, set: { page = $0 })
        let initial = NativePDFCommand()
        func reader(request: Int, command: NativePDFCommand) -> NativeSearchablePDF {
            NativeSearchablePDF(document: document, command: command, page: currentPage,
                                findRequest: request, openLink: { _ in })
        }
        let host = NSHostingView(rootView: reader(request: 0, command: initial))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await waitUntil(in: host) { descendant(host, of: PDFView.self)?.currentPage != nil }
        let pdf = try XCTUnwrap(descendant(host, of: PDFView.self))
        host.rootView = reader(request: 1, command: initial)
        try await waitUntil(in: host) { descendant(host, of: NSTextField.self)?.currentEditor() != nil }
        let field = try XCTUnwrap(descendant(host, of: NSTextField.self))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Page 2", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        host.rootView = reader(request: 1, command: .init(action: .goToPage(1), targetDocument: document))
        host.layoutSubtreeIfNeeded()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(pdf.currentPage === document.page(at: 0))
        XCTAssertNil(pdf.currentSelection)
        XCTAssertEqual(field.stringValue, "Page 2")

        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await waitUntil(in: host) { pdf.currentSelection?.string == "Page 2" }
        XCTAssertTrue(pdf.currentPage === document.page(at: 1))
        XCTAssertEqual(pdf.currentSelection?.string, "Page 2")
    }

    func testGoToPageKeepsZoomAndIgnoresCommandsForAReplacedDocument() async throws {
        let original = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
        let replacement = try XCTUnwrap(PDFDocument(data: NativeSyntheticDocument.data()))
        func reader(_ document: PDFDocument, command: NativePDFCommand) -> NativePDFDocumentView {
            NativePDFDocumentView(document: document, command: command, page: .constant(1), openLink: { _ in })
        }
        let host = NSHostingView(rootView: reader(original, command: .init()))
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 600, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        func pdfView(in view: NSView) -> PDFView? {
            if let pdf = view as? PDFView { return pdf }
            return view.subviews.lazy.compactMap(pdfView).first
        }
        try await settle()
        let pdf = try XCTUnwrap(pdfView(in: host))
        func renderedPageLabel(_ number: Int) throws -> Bool {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let read = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([read])
            return (read.results ?? []).contains { $0.topCandidates(1).first?.string.contains("Page \(number) of 2") == true }
        }
        var firstPagePainted = try renderedPageLabel(1)
        for _ in 0..<12 where !firstPagePainted {
            try await settle()
            firstPagePainted = try renderedPageLabel(1)
        }
        XCTAssertTrue(firstPagePainted, "Opening the PDF must draw its first page before any navigation or zoom")
        pdf.autoScales = false
        pdf.scaleFactor = 1.4
        for page in [2, 1] {
            host.rootView = reader(original, command: .init(action: .goToPage(page), targetDocument: original))
            try await settle()
            XCTAssertTrue(pdf.currentPage === original.page(at: page - 1))
            XCTAssertEqual(pdf.scaleFactor, 1.4, accuracy: 0.001)
            var painted = try renderedPageLabel(page)
            for _ in 0..<6 where !painted {
                try await settle()
                painted = try renderedPageLabel(page)
            }
            XCTAssertTrue(painted, "The page command must draw the destination in the PDF view.")
        }
        for rotation in [0, 90, 180, 270] {
            let target = try XCTUnwrap(original.page(at: 1))
            target.rotation = rotation
            pdf.scaleFactor = 2.5
            host.rootView = reader(original, command: .init(action: .goToPage(2), targetDocument: original))
            try await settle()
            let bounds = pdf.convert(target.bounds(for: pdf.displayBox), from: target)
            let top = pdf.isFlipped ? bounds.minY : bounds.maxY
            XCTAssertGreaterThanOrEqual(top, pdf.visibleRect.minY - 1)
            XCTAssertLessThanOrEqual(top, pdf.visibleRect.maxY + 1)
            XCTAssertEqual(pdf.scaleFactor, 2.5, accuracy: 0.001)
            host.rootView = reader(original, command: .init(action: .goToPage(1), targetDocument: original))
            try await settle()
        }
        for (direction, number) in [(1, 2), (-1, 1)] {
            let source = try XCTUnwrap(pdf.currentPage)
            let bounds = source.bounds(for: pdf.displayBox)
            pdf.go(to: PDFDestination(page: source, at: NSPoint(x: bounds.maxX - 2, y: bounds.minY + 2)))
            try await settle()
            host.rootView = reader(original, command: .init(action: .stepPage(direction), targetDocument: original))
            try await settle()
            let target = try XCTUnwrap(original.page(at: number - 1))
            XCTAssertTrue(pdf.currentPage === target)
            let frame = pdf.convert(target.bounds(for: pdf.displayBox), from: target)
            let corner = NSPoint(x: frame.minX, y: pdf.isFlipped ? frame.minY : frame.maxY)
            XCTAssertTrue(pdf.visibleRect.insetBy(dx: -2, dy: -2).contains(corner))
            XCTAssertEqual(pdf.scaleFactor, 2.5, accuracy: 0.001)
        }
        host.rootView = reader(original, command: .init(action: .stepPage(-1), targetDocument: original))
        try await settle()
        XCTAssertTrue(pdf.currentPage === original.page(at: 0))
        for invalid in [0, -1, 3, Int.max] {
            host.rootView = reader(original, command: .init(action: .goToPage(invalid), targetDocument: original))
            try await settle()
            XCTAssertTrue(pdf.currentPage === original.page(at: 0))
        }
        host.rootView = reader(replacement, command: .init(action: .goToPage(2), targetDocument: original))
        try await settle()
        XCTAssertTrue(pdf.document === replacement)
        XCTAssertTrue(pdf.currentPage === replacement.page(at: 0))
        host.rootView = reader(replacement, command: .init(action: .stepPage(1), targetDocument: original))
        try await settle()
        XCTAssertTrue(pdf.currentPage === replacement.page(at: 0))
    }

    func testFitShowsAnOversizedPDFPageWhenTheWindowShrinks() async throws {
        let document = PDFDocument(), page = PDFPage()
        page.setBounds(CGRect(x: 0, y: 0, width: 4000, height: 6000), for: .mediaBox)
        document.insert(page, at: 0)
        let host = NSHostingView(rootView: NativePDFDocumentView(document: document, command: .init(),
                                                                 page: .constant(1), openLink: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func reader(in view: NSView) -> PDFView? {
            if let pdf = view as? PDFView { return pdf }
            return view.subviews.lazy.compactMap(reader).first
        }
        host.layoutSubtreeIfNeeded()
        let pdf = try XCTUnwrap(reader(in: host))
        func pageFits() -> Bool {
            let bounds = pdf.convert(page.bounds(for: pdf.displayBox), from: page)
            return !bounds.isEmpty && pdf.visibleRect.insetBy(dx: -2, dy: -2).contains(bounds)
        }
        for height in [540, 360] {
            window.setContentSize(NSSize(width: 700, height: height))
            for _ in 0..<40 {
                host.layoutSubtreeIfNeeded()
                if pageFits(), pdf.scaleFactor <= pdf.scaleFactorForSizeToFit + 0.0001 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(pdf.autoScales)
            XCTAssertTrue(pageFits())
            XCTAssertLessThan(pdf.scaleFactor, 0.1)
        }
        pdf.autoScales = false
        pdf.scaleFactor = 1
        window.setContentSize(NSSize(width: 650, height: 420))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(pdf.scaleFactor, 1, accuracy: 0.001)
    }
    func testExtensionlessPDFUsesSynologyTypeAndPreservesOtherFileKinds() throws {
        func metadata(_ type: String, snippet: Bool = false) throws -> ChatFileProperties {
            let data = try JSONSerialization.data(withJSONObject: ["type": type, "is_snippet": snippet])
            return try JSONDecoder().decode(ChatFileProperties.self, from: data)
        }
        for type in ["PDF", " application/pdf; version=1.7"] {
            let file = try metadata(type)
            XCTAssertEqual(NativeDocumentKind.forAttachment(file, filename: "Meeting notes"), .pdf)
            XCTAssertEqual(NativeDocumentKind.forAttachment(file, filename: ""), .pdf)
            XCTAssertEqual(NativeDocumentKind.forAttachment(file, filename: "Notes.txt"), .text)
            XCTAssertNil(NativeDocumentKind.forAttachment(file, filename: "Drawing.unknown"))
        }
        XCTAssertNil(NativeDocumentKind.forAttachment(try metadata("application/pdf-extra"), filename: "Notes"))
        XCTAssertEqual(NativeDocumentKind.forAttachment(try metadata("pdf", snippet: true), filename: "Notes"), .text)
    }

    func testExtensionlessMP3StreamsAndFallsBackWithoutChangingItsSavedName() async throws {
        // MPEG-1 Layer III, 128 kbps at 44.1 kHz, with silent granules.
        let frame = Data([0xff, 0xfb, 0x90, 0x00]) + Data(repeating: 0, count: 413)
        var bytes = Data()
        for _ in 0..<120 { bytes.append(frame) }
        DocumentPreviewStub.payload = bytes
        let chat = try await model()
        let original = "Voice memo"
        chat.channels.append(try searchChannel(94))
        for (channel, thread, ranges) in [(93, 0, true), (93, 8, false), (94, 0, true)] {
            let fields: [String: Any] = ["post_id": 12, "channel_id": channel, "creator_id": 10, "type": "file",
                "thread_id": thread, "create_at": 100, "message": "",
                "file_props": ["name": original, "type": "audio/mpeg", "size": bytes.count]]
            let audio = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
            DocumentPreviewStub.supportsRanges = ranges
            if channel == 94 {
                chat.openSearchDocument(audio, owner: UUID())
            } else {
                if thread == 0 { chat.posts = [audio] }
                else { chat.threadRoot = try post(Int64(thread)); chat.replies = [audio] }
                chat.openDocumentPreview(audio)
            }
            await chat.documentPreviewTask?.value
            guard case .media(let playback) = chat.documentPreviewContent else {
                XCTFail("Expected playable MP3 with range support set to \(ranges)")
                continue
            }
            XCTAssertEqual(chat.attachmentName(audio), original)
            XCTAssertGreaterThan(playback.duration, 3)
            let asset = try XCTUnwrap(playback.player.currentItem?.asset as? AVURLAsset)
            XCTAssertEqual(asset.url.pathExtension, "mp3")
            XCTAssertEqual(asset.url.scheme, "native-chat-media")
            let local = playback.file
            chat.closeDocumentPreview()
            XCTAssertNil(playback.player.currentItem)
            if let local { XCTAssertFalse(FileManager.default.fileExists(atPath: local.path)) }
        }
    }

    func testExtensionlessVideoUsesMP4MetadataForStreamingAndLocalPlayback() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try await NativeSyntheticMedia.files(in: folder)
        DocumentPreviewStub.payload = try Data(contentsOf: files[1])
        let chat = try await model()
        chat.channels.append(try searchChannel(94))
        for (channel, type) in [(93, "MP4"), (94, " video/mp4; codecs=avc1")] {
            let metadata: [String: Any] = ["name": "Site walkthrough", "size": DocumentPreviewStub.payload.count, "type": type]
            let fields: [String: Any] = ["post_id": 15, "channel_id": channel, "creator_id": 10,
                                         "type": "file", "create_at": 100, "message": "", "file_props": metadata]
            let clip = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertNil(NativeDocumentKind.forAttachment(clip.file_props, filename: "Clip.unknown"))
            DocumentPreviewStub.supportsRanges = channel == 93
            if channel == 93 {
                chat.posts = [clip]
                chat.openDocumentPreview(clip)
            } else {
                chat.openSearchDocument(clip, owner: UUID())
            }
            await chat.documentPreviewTask?.value
            guard case .media(let playback) = chat.documentPreviewContent else {
                return XCTFail("Expected video player for \(type)")
            }
            XCTAssertEqual(chat.attachmentName(clip), "Site walkthrough")
            XCTAssertEqual(playback.kind, .video)
            let asset = try XCTUnwrap(playback.player.currentItem?.asset as? AVURLAsset)
            XCTAssertEqual(asset.url.pathExtension, "mp4")
            XCTAssertEqual(asset.url.scheme, "native-chat-media")
            let tracks = try await asset.loadTracks(withMediaType: .video)
            XCTAssertFalse(tracks.isEmpty)
            chat.closeDocumentPreview()
            XCTAssertNil(playback.player.currentItem)
            if asset.url.isFileURL { XCTAssertFalse(FileManager.default.fileExists(atPath: asset.url.path)) }
        }
    }

    func testAudioTypeHintOnlyAppliesToExtensionlessAttachments() throws {
        func metadata(_ type: String) throws -> ChatFileProperties {
            try JSONDecoder().decode(ChatFileProperties.self, from: JSONSerialization.data(withJSONObject: ["type": type]))
        }
        for type in ["MP3", "audio/mpeg", "Aac", " AUDIO/AAC; profile=LC"] {
            let file = try metadata(type)
            XCTAssertEqual(NativeDocumentKind.forAttachment(file, filename: "Recording"), .audio)
            XCTAssertEqual(NativeDocumentKind.forAttachment(file, filename: ""), .audio)
            XCTAssertEqual(NativeDocumentKind.forAttachment(file, filename: "Recording.txt"), .text)
            XCTAssertNil(NativeDocumentKind.forAttachment(file, filename: "Recording.unknown"))
        }
        XCTAssertNil(NativeDocumentKind.forAttachment(try metadata("audio/aac-extra"), filename: "Recording"))
    }

    func testSnippetPreviewKeepsLeadingCodeScalarAndRegularFileConsumesSignature() async throws {
        let model = try await model()
        let source = "\u{FEFF}let value = 42\n"
        let bytes = Data(source.utf8)
        DocumentPreviewStub.payload = bytes
        for snippet in [true, false] {
            let fields: [String: Any] = ["post_id": 12, "channel_id": 93, "creator_id": 10,
                "type": "file", "create_at": 90, "message": "",
                "file_props": ["name": "code.swift", "size": bytes.count, "is_snippet": snippet]]
            let target = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
            model.posts = [target]
            model.openDocumentPreview(target)
            await model.documentPreviewTask?.value
            guard case .text(let text) = model.documentPreviewContent else { return XCTFail("Missing preview") }
            XCTAssertEqual(Data(text.utf8), snippet ? bytes : Data(bytes.dropFirst(3)))
            model.closeDocumentPreview()
        }
    }

    func testExtensionlessTextUsesTheDeclaredTypeInTimelineAndSearch() async throws {
        let bytes = Data("README 👋\r\n<tag>literal text</tag>\n".utf8)
        DocumentPreviewStub.payload = bytes
        let chat = try await model()
        chat.channels.append(try searchChannel(94))
        chat.draft = "Keep this draft"
        let owner = UUID()
        func file(channel: Int, thread: Int = 0, name: String = "README", type: String?, revision: Int) throws -> ChatPost {
            var metadata: [String: Any] = ["name": name, "size": bytes.count, "id": "12"]
            metadata["type"] = type
            let fields: [String: Any] = ["post_id": 12, "channel_id": channel, "creator_id": 10,
                "thread_id": thread, "type": "file", "create_at": 90, "update_at": revision,
                "message": "Read this file", "file_props": metadata]
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        for (channel, thread) in [(93, 0), (93, 8), (94, 0)] {
            let target = try file(channel: channel, thread: thread, type: " Text/Plain; charset=utf-8", revision: 100)
            let stale = try file(channel: channel, thread: thread, type: nil, revision: 99)
            let withdrawn = try file(channel: channel, thread: thread, type: nil, revision: 100)
            if channel == 93 {
                if thread == 0 { chat.posts = [target] }
                else {
                    chat.threadRoot = try post(Int64(thread))
                    chat.replies = [target]
                }
                chat.openDocumentPreview(target)
            } else {
                chat.openSearchDocument(target, owner: owner)
            }
            await chat.documentPreviewTask?.value
            guard case .text(let text) = chat.documentPreviewContent else {
                XCTFail("Missing extensionless text preview for channel \(channel)")
                continue
            }
            XCTAssertEqual(Data(text.utf8), bytes)
            if channel == 93 {
                if thread == 0 { chat.posts = [stale] } else { chat.replies = [stale] }
                XCTAssertNotNil(chat.documentPreviewContent)
                if thread == 0 { chat.posts = [withdrawn] } else { chat.replies = [withdrawn] }
            } else {
                chat.reconcileSearchDocument(owner: owner, results: [stale])
                XCTAssertNotNil(chat.documentPreviewContent)
                chat.reconcileSearchDocument(owner: owner, results: [withdrawn])
            }
            XCTAssertNil(chat.documentPreviewContent)
            XCTAssertNil(chat.documentPreviewPost)
            XCTAssertEqual(chat.selection, 93)
            XCTAssertEqual(chat.draft, "Keep this draft")
        }
        XCTAssertEqual(chat.documentKind(try file(channel: 93, type: "TXT", revision: 100)), .text)
        XCTAssertNil(chat.documentKind(try file(channel: 93, type: "text/plain-extra", revision: 100)))
        XCTAssertNil(chat.documentKind(try file(channel: 93, name: "data.bin", type: "text/plain", revision: 100)))
        XCTAssertEqual(chat.documentKind(try file(channel: 93, name: "data.pdf", type: "text/plain", revision: 100)), .pdf)
    }

    func testPDFDecodingRequiresRealPagesAndKeepsPasswordProtection() throws {
        let document = PDFDocument();document.insert(try XCTUnwrap(PDFPage(image:NSImage(size:NSSize(width:200,height:300),flipped:false) { rect in NSColor.white.setFill();rect.fill();return true })),at:0)
        let data = try XCTUnwrap(document.dataRepresentation())
        guard case .pdf(let decoded) = try NativeDocumentContent.decode(data,kind:.pdf) else { return XCTFail() }
        XCTAssertEqual(decoded.pageCount,1);XCTAssertFalse(decoded.isLocked)
        let encrypted = try XCTUnwrap(document.dataRepresentation(options:[PDFDocumentWriteOption.ownerPasswordOption:"synthetic-owner",PDFDocumentWriteOption.userPasswordOption:"synthetic-reader"]))
        guard case .pdf(let locked) = try NativeDocumentContent.decode(encrypted,kind:.pdf) else { return XCTFail() }
        XCTAssertTrue(locked.isLocked);XCTAssertFalse(locked.unlock(withPassword:"wrong"));XCTAssertTrue(locked.unlock(withPassword:"synthetic-reader"))
    }
    func testAuthenticatedOriginalRouteSuppressesReadingAndRetryRecovers() async throws {
        let model = try await model();let target = try post();model.posts = [target]
        var requestBody = ""
        DocumentPreviewStub.onRequest = { requestBody = String(decoding:$0.httpBody ?? Data(),as:UTF8.self) }
        DocumentPreviewStub.payload = Data([0,1])
        model.updateReadingVisibility(active:true,atBottom:true);XCTAssertNotNil(model.notificationVisibleLocation)
        model.openDocumentPreview(target);await model.documentPreviewTask?.value
        XCTAssertTrue(requestBody.contains("method=get"));XCTAssertTrue(requestBody.contains("post_id=1"));XCTAssertNotNil(model.documentPreviewError);XCTAssertNil(model.notificationVisibleLocation)
        DocumentPreviewStub.payload = Data("Native plain text".utf8)
        model.retryDocumentPreview();await model.documentPreviewTask?.value
        XCTAssertNil(model.documentPreviewError)
        guard case .text(let text) = model.documentPreviewContent else { return XCTFail() };XCTAssertEqual(text,"Native plain text")
        model.closeDocumentPreview();model.updateReadingVisibility(active:true,atBottom:true);XCTAssertNotNil(model.notificationVisibleLocation)
    }
    func testDeclaredSizeAndContextPreventUnnecessaryRequests() async throws {
        let model = try await model();var requests = 0;DocumentPreviewStub.onRequest = { _ in requests += 1 }
        model.openDocumentPreview(try post(name:"large.txt",size:NativeDocumentKind.text.limit+1));await model.documentPreviewTask?.value
        XCTAssertNotNil(model.documentPreviewError);XCTAssertEqual(requests,0);model.closeDocumentPreview()
        model.openDocumentPreview(try post(channel:94));XCTAssertNil(model.documentPreviewPost)
        model.openDocumentPreview(try post(name:"private.exe"));XCTAssertNil(model.documentPreviewPost)
    }
    func testOfficeOriginalUsesAuthenticatedRouteAndCloseRemovesPrivatePreview() async throws {
        let model = try await model(); let target = try post(name:"Fixture.rtf")
        DocumentPreviewStub.payload = Data("{\\rtf1\\ansi Native office document.}".utf8)
        model.openDocumentPreview(target); await model.documentPreviewTask?.value
        XCTAssertNil(model.documentPreviewError)
        guard case .quickLook(let resource) = model.documentPreviewContent else { return XCTFail("Office resource unavailable") }
        let file = resource.file
        XCTAssertEqual(try Data(contentsOf:file),DocumentPreviewStub.payload)
        model.closeDocumentPreview();XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }
    func testEncryptedOfficeDocumentsDoNotEnterSystemPreviewCache() async throws {
        let model = try await model()
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Encrypted","type":"anonymous","encrypted":true,"unread":0}"#.utf8))]
        var requests = 0;DocumentPreviewStub.onRequest = { _ in requests += 1 }
        let target = try post(name:"Fixture.docx")
        XCTAssertFalse(model.canPreviewDocument(target));model.openDocumentPreview(target)
        XCTAssertNil(model.documentPreviewPost);XCTAssertEqual(requests,0)
    }
    func testOriginalBytesAreBoundedAuthenticatedAndDecryptedBeforeDecode() async throws {
        func network()->URLSession { let c = URLSessionConfiguration.ephemeral;c.protocolClasses = [DocumentPreviewStub.self];return URLSession(configuration:c) }
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://synthetic.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:network(),makeAttachmentNetwork:network)
        try await api.discover()
        let key = Data(repeating:7,count:32),plain = Data("Encrypted synthetic text".utf8)
        DocumentPreviewStub.payload = try ChatContentCrypto.encryptAttachment(plain,key:key)
        let decrypted = try await api.documentPreviewData(postID:1,maximumBytes:1024,decryptionKey:key)
        XCTAssertEqual(decrypted,plain)
        DocumentPreviewStub.payload = Data(repeating:65,count:100)
        do { _ = try await api.documentPreviewData(postID:1,maximumBytes:99);XCTFail("Oversized original accepted") } catch { }
        DocumentPreviewStub.attachmentHeader = false
        DocumentPreviewStub.payload = Data(#"{"success":false,"error":{"code":119}}"#.utf8)
        do { _ = try await api.documentPreviewData(postID:1,maximumBytes:1024);XCTFail("API error accepted as a document") } catch { }
    }
    #if DEBUG
    func testMediaLeaseRecoveryPreservesLiveInstancesAndForeignFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-media-lease-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let first = NativeMediaTemporaryFiles(root:root,namespace:"preview"),second = NativeMediaTemporaryFiles(root:root,namespace:"preview")
        let live = try first.create(extension:"wav");try Data("active synthetic".utf8).write(to:live)
        second.cleanAbandoned();XCTAssertTrue(FileManager.default.fileExists(atPath:live.path))
        let abandoned = root.appendingPathComponent("native-chat-media-v1-preview-abandoned")
        try FileManager.default.createDirectory(at:abandoned,withIntermediateDirectories:false)
        try Data("SynologyChatNative media cache v1\n".utf8).write(to:abandoned.appendingPathComponent(".lease"))
        try Data("abandoned synthetic".utf8).write(to:abandoned.appendingPathComponent("attachment.wav"))
        let foreign = root.appendingPathComponent("native-chat-media-v1-other-unrelated")
        try FileManager.default.createDirectory(at:foreign,withIntermediateDirectories:false)
        second.cleanAbandoned()
        XCTAssertFalse(FileManager.default.fileExists(atPath:abandoned.path));XCTAssertTrue(FileManager.default.fileExists(atPath:foreign.path));XCTAssertTrue(FileManager.default.fileExists(atPath:live.path))
        first.removeAll();XCTAssertFalse(FileManager.default.fileExists(atPath:live.path));first.removeAll()
    }
    func testMediaTerminationDisposesOpenPlayerWithoutSigningOut() async throws {
        DocumentPreviewStub.payload = NativeSyntheticMedia.wave()
        let model = try await model();model.openDocumentPreview(try post(name:"synthetic.wav",size:0));await model.documentPreviewTask?.value
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail() }
        let file = try XCTUnwrap(playback.file)
        model.prepareForTermination()
        XCTAssertTrue(model.connected);XCTAssertNil(model.documentPreviewContent);XCTAssertNil(playback.player.currentItem);XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }
    func testAudioUsesPrivateLocalFileDoesNotAutoplayAndDisposalStopsPlayback() async throws {
        let playback = try await NativeMediaPlayback.load(NativeSyntheticMedia.wave(),kind:.audio,filename:"synthetic.wav")
        let file = try XCTUnwrap(playback.file)
        XCTAssertTrue(file.isFileURL);XCTAssertEqual(file.lastPathComponent,"attachment.wav")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? Int,0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath:file.deletingLastPathComponent().path)[.posixPermissions] as? Int,0o700)
        XCTAssertEqual(playback.duration,3,accuracy:0.05);XCTAssertEqual(playback.player.rate,0)
        XCTAssertEqual((playback.player.currentItem?.asset as? AVURLAsset)?.url,file)
        XCTAssertEqual(playback.player.currentItem?.asset.referenceRestrictions,.forbidAll)
        XCTAssertFalse(playback.player.allowsExternalPlayback)
        playback.player.volume = 0;playback.player.play()
        for _ in 0..<100 { if playback.player.currentTime().seconds > 0.05 { break };try await Task.sleep(nanoseconds:20_000_000) }
        XCTAssertGreaterThan(playback.player.currentTime().seconds,0)
        playback.dispose();XCTAssertEqual(playback.player.rate,0);XCTAssertNil(playback.player.currentItem)
        XCTAssertFalse(FileManager.default.fileExists(atPath:file.path));playback.dispose()
    }
    func testVideoContainsPlayableVideoAndClosingModelRemovesOwnedMedia() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-media-unit-"+UUID().uuidString)
        let files = try await NativeSyntheticMedia.files(in:folder)
        defer { try? FileManager.default.removeItem(at:folder) }
        DocumentPreviewStub.payload = try Data(contentsOf:files[1])
        let model = try await model();let target = try post(name:"synthetic.mp4",size:0)
        model.openDocumentPreview(target);await model.documentPreviewTask?.value
        XCTAssertNil(model.documentPreviewError)
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail() }
        XCTAssertEqual(playback.kind,.video);XCTAssertGreaterThan(playback.duration,2.8)
        let file = try XCTUnwrap(playback.file)
        model.selection = 94
        XCTAssertNil(model.documentPreviewPost);XCTAssertNil(playback.player.currentItem);XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }
    func testFullAudioPlayerHandlesSpaceAndLeavesTheEditorInControlOfTyping() async throws {
        let playback = try await NativeMediaPlayback.load(silentAudio(), kind: .audio, filename: "controls.wav")
        defer { playback.dispose() }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 650, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let parent = NSView(frame: window.contentLayoutRect)
        window.contentView = parent
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        parent.addSubview(editor)
        func space(repeating: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeating, keyCode: 49))
            window.sendEvent(event)
        }

        let player = NativeMediaPlayerView(playback: playback, retry: {})
        for editing in [false, true] {
            if editing {
                XCTAssertTrue(window.makeFirstResponder(editor))
                editor.string = "Test"
                editor.setSelectedRange(NSRange(location: 4, length: 0))
            }
            let host = NSHostingView(rootView: player)
            host.frame = NSRect(x: 0, y: 60, width: 620, height: 420)
            parent.addSubview(host)
            defer { host.removeFromSuperview() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            if editing {
                XCTAssertTrue(window.firstResponder === editor)
                try space()
                XCTAssertEqual(editor.string, "Test ")
                XCTAssertEqual(playback.player.rate, 0)
            } else {
                XCTAssertEqual((window.firstResponder as? NSSlider)?.cell?.accessibilityLabel(), "Audio position")
                try space()
                XCTAssertGreaterThan(playback.player.rate, 0)
                try space(repeating: true)
                XCTAssertGreaterThan(playback.player.rate, 0)
                try space()
                XCTAssertEqual(playback.player.rate, 0)
            }
        }
    }

    func testAudioSlidersExposeNamedAdjustableValuesInTheWindowAccessibilityTree() async throws {
        let playback = try await NativeMediaPlayback.load(silentAudio(), kind: .audio, filename: "controls.wav")
        defer { playback.dispose() }
        let host = NSHostingView(rootView: NativeMediaPlayerView(playback: playback, retry: {})
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        var elements: [AnyObject] = [window], seen = Set<ObjectIdentifier>()
        var sliders: [String: NSSliderCell] = [:]
        var speedMenu: AnyObject?
        while let element = elements.popLast() {
            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
            if element.accessibilityRole?() == .menuButton { speedMenu = element }
            if element.accessibilityRole?() == .slider, let cell = element as? NSSliderCell,
               let label = cell.accessibilityLabel() { sliders[label] = cell }
            elements.append(contentsOf: (element.accessibilityChildren?() ?? []).map { $0 as AnyObject })
        }
        XCTAssertEqual(speedMenu?.accessibilityTitle?(), "Playback speed, 1x")
        let position = try XCTUnwrap(sliders["Audio position"])
        let volume = try XCTUnwrap(sliders["Audio volume"])
        volume.setAccessibilityValue(NSNumber(value: 0.25))
        position.setAccessibilityValue(NSNumber(value: 1))
        for _ in 0..<30 where volume.accessibilityValueDescription() != "25 percent"
            || position.accessibilityValueDescription() != "00:01 of 00:03" {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(playback.player.volume, 0.25)
        XCTAssertEqual(playback.player.currentTime().seconds, 1, accuracy: 0.05)
        XCTAssertEqual(volume.accessibilityValueDescription(), "25 percent")
        XCTAssertEqual(position.accessibilityValueDescription(), "00:01 of 00:03")
        XCTAssertTrue(volume.accessibilityPerformIncrement())
        XCTAssertGreaterThan(playback.volume, 0.25)
        XCTAssertTrue(volume.accessibilityPerformDecrement())
        XCTAssertEqual(playback.volume, 0.25, accuracy: 0.001)
        XCTAssertEqual(playback.player.rate, 0)
    }

    func testMediaRetryRestoresPausedPositionSpeedAndSoundAcrossAnotherFailedTransfer() async throws {
        let bytes = silentAudio()
        DocumentPreviewStub.payload = bytes
        let model = try await model(), target = try post(name: "retry.wav", size: bytes.count)
        model.openDocumentPreview(target)
        await model.documentPreviewTask?.value
        guard case .media(let first) = model.documentPreviewContent else { return XCTFail("Missing player") }
        first.setVolume(0.25)
        first.player.isMuted = true
        first.setRate(1.5)
        first.seek(to: 1)
        for _ in 0..<60 where abs(first.player.currentTime().seconds - 1) > 0.05 {
            try await Task.sleep(for: .milliseconds(20))
        }
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: first.player.currentItem)
        for _ in 0..<60 where first.failure == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(first.failure)
        DocumentPreviewStub.payload = Data("interrupted transfer".utf8)
        model.retryDocumentPreview()
        await model.documentPreviewTask?.value
        XCTAssertNotNil(model.documentPreviewError)
        DocumentPreviewStub.payload = bytes
        model.retryDocumentPreview()
        await model.documentPreviewTask?.value
        guard case .media(let next) = model.documentPreviewContent else { return XCTFail("Retry failed") }
        XCTAssertTrue(next.player.isMuted)
        XCTAssertEqual(next.player.volume, 0.25)
        XCTAssertEqual(next.rate, 1.5)
        XCTAssertEqual(next.player.rate, 0)
        for _ in 0..<40 where abs(next.player.currentTime().seconds - 1) > 0.05 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(next.player.currentTime().seconds, 1, accuracy: 0.05)
        model.openDocumentPreview(target)
        await model.documentPreviewTask?.value
        guard case .media(let fresh) = model.documentPreviewContent else { return XCTFail("Missing fresh player") }
        XCTAssertFalse(fresh.player.isMuted)
        XCTAssertEqual(fresh.player.volume, 1)
        XCTAssertEqual(fresh.rate, 1)
        XCTAssertEqual(fresh.player.rate, 0)
        model.closeDocumentPreview()
    }

    func testRetryInLastFramesFinishesInsteadOfReplayingFromTheBeginning() async throws {
        let playback = try await NativeMediaPlayback.load(silentAudio(), kind: .audio, filename: "retry.wav")
        defer { playback.dispose() }
        playback.restore(.init(shouldPlay: true, position: playback.duration - 0.03, muted: true))
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(15))
            if playback.player.currentTime().seconds > playback.duration - 0.01 { break }
        }
        XCTAssertEqual(playback.player.currentTime().seconds, playback.duration, accuracy: 0.02)
    }

    func testExplicitPlayActionStartsMediaAfterAuthenticatedLoad() async throws {
        DocumentPreviewStub.payload = NativeSyntheticMedia.wave()
        let model = try await model()
        model.openDocumentPreview(try post(name:"synthetic.wav",size:DocumentPreviewStub.payload.count),playMedia:true)
        await model.documentPreviewTask?.value
        guard case .media(let media) = model.documentPreviewContent else { return XCTFail() }
        media.setVolume(0)
        XCTAssertGreaterThan(media.player.rate,0)
        model.closeDocumentPreview();XCTAssertEqual(media.player.rate,0);XCTAssertNil(media.player.currentItem)
    }
    func testModelStreamsKnownSizeAudioWithOpaqueURLAndNoPlaintextFile() async throws {
        DocumentPreviewStub.payload = NativeSyntheticMedia.wave(); DocumentPreviewStub.supportsRanges = true
        let model = try await model(); var headers: [String?] = []
        DocumentPreviewStub.onRequest = { headers.append($0.value(forHTTPHeaderField: "Range")) }
        model.openDocumentPreview(try post(name: "synthetic.wav", size: DocumentPreviewStub.payload.count))
        await model.documentPreviewTask?.value
        XCTAssertNil(model.documentPreviewError)
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail("Streaming player unavailable") }
        XCTAssertNil(playback.file); XCTAssertEqual(playback.duration, 3, accuracy: 0.05); XCTAssertEqual(playback.player.rate, 0)
        let asset = try XCTUnwrap(playback.player.currentItem?.asset as? AVURLAsset)
        XCTAssertEqual(asset.url.scheme, "native-chat-media"); XCTAssertNil(asset.url.query)
        XCTAssertEqual(asset.referenceRestrictions, .forbidAll); XCTAssertFalse(playback.player.allowsExternalPlayback)
        XCTAssertFalse(headers.isEmpty); XCTAssertTrue(headers.allSatisfy { $0?.hasPrefix("bytes=") == true })
        model.closeDocumentPreview(); XCTAssertNil(playback.player.currentItem)
        let count = headers.count
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(headers.count, count)
    }
    func testModelUsesOneProgressiveResponseWhenServerIgnoresRanges() async throws {
        DocumentPreviewStub.payload = NativeSyntheticMedia.wave()
        let model = try await model(); var headers: [String?] = []
        DocumentPreviewStub.onRequest = { headers.append($0.value(forHTTPHeaderField: "Range")) }
        model.openDocumentPreview(try post(name: "synthetic.wav", size: DocumentPreviewStub.payload.count))
        await model.documentPreviewTask?.value
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail("Fallback player unavailable") }
        XCTAssertNil(playback.file)
        XCTAssertEqual(headers.count, 1)
        XCTAssertNotNil(headers.first ?? nil)
        model.closeDocumentPreview()
    }
    func testModelSignOutDuringStreamingSetupCancelsRangeWithoutFallback() async throws {
        DocumentPreviewStub.payload = NativeSyntheticMedia.wave(); DocumentPreviewStub.supportsRanges = true
        let model = try await model()
        let started = expectation(description: "Streaming range started"), stopped = expectation(description: "Streaming range stopped")
        started.assertForOverFulfill = false; stopped.assertForOverFulfill = false
        let completed = expectation(description: "Streaming setup retired")
        DocumentPreviewStub.stall = true
        DocumentPreviewStub.onRequest = { request in XCTAssertNotNil(request.value(forHTTPHeaderField: "Range")); started.fulfill() }
        DocumentPreviewStub.onStop = { stopped.fulfill() }
        model.openDocumentPreview(try post(name: "synthetic.wav", size: DocumentPreviewStub.payload.count))
        let task = model.documentPreviewTask
        Task { await task?.value; completed.fulfill() }
        await fulfillment(of: [started], timeout: 3)
        model.signOutLocally()
        await fulfillment(of: [stopped, completed], timeout: 3)
        XCTAssertNil(model.documentPreviewContent); XCTAssertNil(model.documentPreviewError); XCTAssertNil(model.documentPreviewPost)
    }
    func testMalformedAndWrongTrackMediaCleanTheirTemporaryFiles() async throws {
        func folders()->Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath:FileManager.default.temporaryDirectory.path))?.filter { $0.hasPrefix("native-chat-media-") } ?? []) }
        let before = folders()
        for (bytes,kind,name) in [(Data("not media".utf8),NativeDocumentKind.audio,"bad.mp3"),(NativeSyntheticMedia.wave(),.video,"wrong.mp4")] {
            do { _ = try await NativeMediaPlayback.load(bytes,kind:kind,filename:name);XCTFail("Invalid media accepted") } catch { }
        }
        XCTAssertEqual(folders(),before)
    }
    func testSignOutAndLockClearLoadedAudio() async throws {
        DocumentPreviewStub.payload = NativeSyntheticMedia.wave()
        for signout in [false,true] {
            let model = try await model();let target = try post(name:"synthetic.wav",size:0)
            model.openDocumentPreview(target);await model.documentPreviewTask?.value
            guard case .media(let playback) = model.documentPreviewContent else { return XCTFail() }
            let file = try XCTUnwrap(playback.file)
            if signout { model.signOutLocally() } else { model.lockEncryption(reload:false) }
            XCTAssertNil(model.documentPreviewContent);XCTAssertNil(playback.player.currentItem);XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
        }
    }

    func testTruncatedLargeSequentialResponseFailsWithoutRequestingAnotherCopy() async throws {
        DocumentPreviewStub.payload = silentAudio()
        DocumentPreviewStub.supportsRanges = false
        let model = try await model()
        var requests = [URLRequest]()
        DocumentPreviewStub.onRequest = { requests.append($0) }
        for name in ["large.mp3", "large.mp4"] {
            requests.removeAll()
            model.openDocumentPreview(try post(name: name, size: NativeDocumentKind.audio.limit + 1))
            await model.documentPreviewTask?.value
            XCTAssertFalse(requests.isEmpty)
            XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Range") != nil })
            XCTAssertNil(model.documentPreviewContent)
            XCTAssertNotNil(model.documentPreviewError)
        }
    }
    #endif
    func testClosingSelectionLockRemovalAndSignOutCancelPendingData() async throws {
        for action in 0..<5 {
            let model = try await model();let target = try post()
            let started = expectation(description:"Document request started"),stopped = expectation(description:"Document request cancelled")
            DocumentPreviewStub.stall = true;DocumentPreviewStub.onRequest = { _ in started.fulfill() };DocumentPreviewStub.onStop = { stopped.fulfill() }
            model.openDocumentPreview(target);let task = model.documentPreviewTask
            await fulfillment(of:[started],timeout:2)
            switch action { case 0:model.closeDocumentPreview();case 1:model.selection = 94;case 2:model.lockEncryption(reload:false);case 3:model.channels = [];default:model.signOutLocally() }
            await task?.value;await fulfillment(of:[stopped],timeout:2)
            XCTAssertNil(model.documentPreviewPost);XCTAssertNil(model.documentPreviewContent);XCTAssertNil(model.documentPreviewError)
            DocumentPreviewStub.stall = false
        }
    }
    private func searchChannel(_ id:Int64,overrides:[String:Any] = [:]) throws -> ChatChannel {
        var fields:[String:Any] = ["channel_id":id,"name":"Synthetic research","type":"public","encrypted":false,"is_joined":true,"unread":0]
        fields.merge(overrides,uniquingKeysWith:{ _,new in new });return try JSONDecoder().decode(ChatChannel.self,from:JSONSerialization.data(withJSONObject:fields))
    }
    func testSearchTextPreviewUsesOriginalChannelWithoutChangingSelectionOrDraft() async throws {
        DocumentPreviewStub.payload = Data("Synthetic e\u{301} 😀\r\nsearch document\n".utf8)
        let model = try await model(),target = try post(channel:94),owner = UUID();model.channels.append(try searchChannel(94));model.draft = "Keep the unsent draft"
        XCTAssertFalse(model.canPreviewDocument(target));XCTAssertTrue(model.canPreviewSearchDocument(target))
        model.openSearchDocument(target,owner:owner);await model.documentPreviewTask?.value
        guard case .text(let text) = model.documentPreviewContent else { return XCTFail("Search text did not load") }
        XCTAssertEqual(Data(text.utf8),DocumentPreviewStub.payload);XCTAssertEqual(model.searchDocumentOwner,owner);XCTAssertEqual(model.selection,93);XCTAssertEqual(model.draft,"Keep the unsent draft")
        XCTAssertFalse(model.canPreviewDocument(try post(2,channel:94)))
        model.closeDocumentPreview();XCTAssertNil(model.searchDocumentOwner);XCTAssertFalse(model.canPreviewDocument(target))
    }
    func testSearchPDFPreviewDecodesAndSourceJumpSelectsOriginalChannel() async throws {
        DocumentPreviewStub.payload = try NativeSyntheticDocument.data()
        let model = try await model(),target = try post(name:"research.pdf",size:DocumentPreviewStub.payload.count,channel:94,thread:10);model.channels.append(try searchChannel(94))
        model.openSearchDocument(target,owner:UUID());await model.documentPreviewTask?.value
        guard case .pdf(let pdf) = model.documentPreviewContent else { return XCTFail("Search PDF did not load") }
        XCTAssertEqual(pdf.pageCount,2);XCTAssertEqual(model.selection,93)
        let editor = UUID()
        model.beginMessageEditing(owner: editor)
        XCTAssertFalse(model.jumpFromDocumentPreview())
        XCTAssertEqual(model.activeMessageEditor, editor)
        XCTAssertEqual(model.documentPreviewPost?.id, target.id)
        XCTAssertEqual(model.selection, 93)
        model.endMessageEditing(owner: editor)
        XCTAssertTrue(model.jumpFromDocumentPreview());XCTAssertEqual(model.selection,94);XCTAssertNil(model.documentPreviewPost);XCTAssertNil(model.searchDocumentOwner)
    }
    func testSearchAudioStreamsPausedAndRevokedChannelStopsPlayer() async throws {
        DocumentPreviewStub.payload = silentAudio();DocumentPreviewStub.supportsRanges = true
        let model = try await model(),target = try post(name:"research.wav",size:DocumentPreviewStub.payload.count,channel:94);model.channels.append(try searchChannel(94))
        model.openSearchDocument(target,owner:UUID());await model.documentPreviewTask?.value
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail("Search audio did not load") }
        XCTAssertNil(playback.file);XCTAssertEqual(playback.player.rate,0);XCTAssertEqual(model.selection,93);XCTAssertNotNil(model.searchDocumentOwner)
        model.channels = [try searchChannel(93),try searchChannel(94,overrides:["is_closed":true])]
        XCTAssertNil(model.searchDocumentOwner);XCTAssertNil(model.documentPreviewContent);XCTAssertNil(playback.player.currentItem)
    }
    func testSearchVideoFallbackOwnsLocalFileAndSelectionChangeDisposesIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-search-video-"+UUID().uuidString)
        let sources = try await NativeSyntheticMedia.files(in:folder);defer { try? FileManager.default.removeItem(at:folder) }
        DocumentPreviewStub.payload = try Data(contentsOf:sources[1]);DocumentPreviewStub.supportsRanges = false
        let model = try await model(),target = try post(name:"research.mp4",size:0,channel:94);model.channels.append(try searchChannel(94))
        model.openSearchDocument(target,owner:UUID());await model.documentPreviewTask?.value
        guard case .media(let playback) = model.documentPreviewContent else { return XCTFail("Search video did not load") }
        let local = try XCTUnwrap(playback.file);XCTAssertEqual(playback.kind,.video);XCTAssertEqual(playback.player.rate,0);XCTAssertTrue(FileManager.default.fileExists(atPath:local.path))
        model.selection = 94
        XCTAssertNil(model.searchDocumentOwner);XCTAssertNil(model.documentPreviewContent);XCTAssertNil(playback.player.currentItem);XCTAssertFalse(FileManager.default.fileExists(atPath:local.path));XCTAssertTrue(FileManager.default.fileExists(atPath:sources[1].path))
    }
    func testSearchDocumentScopeRejectsUnsupportedAndPrivateResultsBeforeFetch() async throws {
        let model = try await model();model.channels.append(try searchChannel(94));var reads = 0;DocumentPreviewStub.onRequest = { _ in reads += 1 }
        let unsupported = try post(name:"research.unknown-extension",channel:94)
        model.openSearchDocument(unsupported,owner:UUID());XCTAssertNil(model.documentPreviewPost)
        let target = try post(channel:94)
        for flags in [["encrypted":true],["is_joined":false],["is_closed":true],["hide_global_at":1000]] as [[String:Any]] {
            model.channels = [try searchChannel(93),try searchChannel(94,overrides:flags)];model.openSearchDocument(target,owner:UUID());XCTAssertNil(model.documentPreviewPost)
        }
        XCTAssertEqual(reads,0);XCTAssertNil(model.searchDocumentOwner)
    }
    func testSearchCaptionUpdateKeepsLoadedPDFUntilTheFileIsReplaced() async throws {
        let model = try await model(), owner = UUID()
        model.channels.append(try searchChannel(94))
        DocumentPreviewStub.payload = try NativeSyntheticDocument.data()
        func result(revision: Int, fileID: Int, caption: String) throws -> ChatPost {
            let fields: [String: Any] = [
                "post_id": 12, "channel_id": 94, "creator_id": 10, "thread_id": 8, "type": "file",
                "create_at": 100, "update_at": revision, "message": caption,
                "file_props": ["id": fileID, "name": "sample.pdf", "size": DocumentPreviewStub.payload.count]
            ]
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let original = try result(revision: 100, fileID: 1, caption: "First caption")
        model.openSearchDocument(original, owner: owner)
        await model.documentPreviewTask?.value
        guard case .pdf(let document) = model.documentPreviewContent else { return XCTFail("Expected a loaded PDF") }

        let edited = try result(revision: 101, fileID: 1, caption: "Edited caption")
        model.reconcileSearchDocument(owner: owner, results: [edited])
        model.reconcileSearchDocument(owner: owner, results: [original])
        XCTAssertEqual(model.documentPreviewPost?.message, edited.message)
        guard case .pdf(let current) = model.documentPreviewContent else { return XCTFail("Expected the edited PDF to stay open") }
        XCTAssertTrue(current === document)

        let replacement = try result(revision: 102, fileID: 2, caption: "Replacement")
        model.reconcileSearchDocument(owner: owner, results: [replacement])
        XCTAssertNil(model.documentPreviewPost)
        XCTAssertNil(model.documentPreviewContent)
    }
    func testSearchResultsOnlyRetireTheOwningWindowsPendingDocument() async throws {
        let model = try await model(), owner = UUID(), target = try post(channel: 94)
        model.channels.append(try searchChannel(94))
        let started = expectation(description: "Search document request started")
        let stopped = expectation(description: "Search document request cancelled")
        DocumentPreviewStub.stall = true
        DocumentPreviewStub.onRequest = { _ in started.fulfill() }
        DocumentPreviewStub.onStop = { stopped.fulfill() }
        model.openSearchDocument(target, owner: owner)
        let task = model.documentPreviewTask
        await fulfillment(of: [started], timeout: 2)

        model.reconcileSearchDocument(owner: UUID(), results: [])
        model.reconcileSearchDocument(owner: owner, results: [target])
        XCTAssertEqual(model.searchDocumentOwner, owner)
        XCTAssertTrue(model.documentPreviewLoading)

        model.reconcileSearchDocument(owner: owner, results: [try post(channel: 93)])
        await task?.value
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertNil(model.searchDocumentOwner)
        XCTAssertNil(model.documentPreviewPost)
        XCTAssertNil(model.documentPreviewContent)
    }
    func testSearchDeletionClosesOnlyOriginalsFromThatConversationAndThread() async throws {
        let model = try await model()
        let source = try post(11, name: "sample.pdf", channel: 93, thread: 10)
        let unrelated = try post(12, name: "other.pdf", channel: 93)
        let original = try XCTUnwrap(model.originalWindow(for: .current(source), style: .dark))
        let other = try XCTUnwrap(model.originalWindow(for: .current(unrelated), style: .dark))
        defer { original.close(); other.close() }
        func page(deletingRootIn channel: Int64) throws -> ReadableMessageSearchPage {
            let fields: [String: Any] = ["post_id": 10, "channel_id": channel, "creator_id": 10, "type": "text",
                                         "message": "", "create_at": 1000, "delete_at": 1010]
            let deletion = try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: fields))
            return ReadableMessageSearchPage(scopedPosts: [deletion], position: ChatSearchPagePosition())
        }
        model.reconcileResultAttachments(try page(deletingRootIn: 94))
        XCTAssertNotNil(original.window?.contentView)
        model.reconcileResultAttachments(try page(deletingRootIn: 93))
        XCTAssertNil(original.window?.contentView)
        XCTAssertNotNil(other.window?.contentView)
    }
    func testResultPagesKeepNewestMatchingOriginalAndIgnoreOlderTimelineAttachment() async throws {
        func revision(_ version: Int, fileID: Int) throws -> ChatPost {
            let row: [String: Any] = ["post_id": 11, "channel_id": 93, "creator_id": 10, "type": "file",
                                       "create_at": 1000, "update_at": version, "message": "Caption " + String(version),
                                       "file_props": ["id": fileID, "name": "sample.pdf", "size": 100]]
            return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let model = try await model()
        let initial = try revision(1001, fileID: 1), caption = try revision(1005, fileID: 1)
        let intermediate = try revision(1003, fileID: 2), replacement = try revision(1007, fileID: 3)
        let viewer = try XCTUnwrap(model.originalWindow(for: .current(initial), style: .dark))
        defer { viewer.close() }
        model.reconcileResultAttachments(.init(scopedPosts: [intermediate, caption], position: .init()))
        XCTAssertEqual(viewer.post.update_at, caption.update_at)
        model.posts = [intermediate]
        viewer.checkAccess()
        model.reconcileResultAttachments(.init(scopedPosts: [intermediate], position: .init()))
        XCTAssertNotNil(viewer.window?.contentView)
        XCTAssertTrue(model.originalWindow(for: .current(caption), style: .dark) === viewer)
        model.reconcileResultAttachments(.init(scopedPosts: [replacement], position: .init()))
        XCTAssertNil(viewer.window?.contentView)
        XCTAssertNil(viewer.task)
    }

    func testClosingSearchDocumentCancelsItsReadBeforeNewOwnerPublishes() async throws {
        let model = try await model();model.channels.append(try searchChannel(94))
        let began = expectation(description:"Old search document held"),stopped = expectation(description:"Old search read cancelled")
        DocumentPreviewStub.stall = true;DocumentPreviewStub.onRequest = { _ in began.fulfill() };DocumentPreviewStub.onStop = { stopped.fulfill() }
        model.openSearchDocument(try post(channel:94),owner:UUID());let old = model.documentPreviewTask
        await fulfillment(of:[began],timeout:2);model.closeDocumentPreview();await old?.value;await fulfillment(of:[stopped],timeout:2)
        DocumentPreviewStub.stall = false;DocumentPreviewStub.onRequest = nil;DocumentPreviewStub.onStop = nil;DocumentPreviewStub.payload = Data("New search result".utf8)
        let owner = UUID();model.openSearchDocument(try post(2,channel:94),owner:owner);await model.documentPreviewTask?.value
        guard case .text(let text) = model.documentPreviewContent else { return XCTFail() }
        XCTAssertEqual(text,"New search result");XCTAssertEqual(model.searchDocumentOwner,owner);XCTAssertEqual(model.documentPreviewPost?.id,2);XCTAssertNil(model.documentPreviewError)
    }
    func testOrdinaryPreviewReplacesSearchOwnerWithoutBroadeningOtherSources() async throws {
        DocumentPreviewStub.payload = Data("Synthetic document".utf8)
        let model = try await model(),target = try post(channel:94);model.channels.append(try searchChannel(94))
        model.openSearchDocument(target,owner:UUID());await model.documentPreviewTask?.value
        XCTAssertTrue(model.canPreviewDocument(target));XCTAssertFalse(model.canPreviewDocument(try post(2,channel:94)))
        model.openDocumentPreview(try post(3));await model.documentPreviewTask?.value
        XCTAssertNil(model.searchDocumentOwner);XCTAssertEqual(model.documentPreviewPost?.id,3);XCTAssertFalse(model.canPreviewDocument(target))
        model.openSearchDocument(target,owner:UUID());model.signOutLocally();XCTAssertNil(model.searchDocumentOwner);XCTAssertNil(model.documentPreviewContent)
    }

}

private final class DocumentPreviewStub: URLProtocol {
    static var supportsRanges = false
    static var attachmentHeader = true
    static var payload = Data()
    static var stall = false
    static var onRequest: ((URLRequest) -> Void)?
    static var onStop: (() -> Void)?
    private var stopped: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let discovery = request.url!.path.contains("SYNO.API.Info")
        if !discovery {
            var observed = request
            if observed.httpBody == nil, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
                observed.httpBody = bytes
            }
            Self.onRequest?(observed)
            if Self.stall { stopped = Self.onStop; return }
        }
        var bytes = discovery ? Data(#"{"success":true,"data":{"SYNO.Chat.Post.File":{"path":"entry.cgi","minVersion":1,"maxVersion":2,"requestFormat":"JSON"}}}"#.utf8) : Self.payload
        var headers = discovery ? ["Content-Type": "application/json"] : ["Content-Type": "application/octet-stream", "Content-Disposition": "attachment; filename=synthetic.txt"]
        if !discovery && !Self.attachmentHeader { headers.removeValue(forKey:"Content-Disposition") }
        var status = 200
        if !discovery, Self.supportsRanges, let raw = request.value(forHTTPHeaderField: "Range"), raw.hasPrefix("bytes=") {
            let bounds = raw.dropFirst(6).split(separator: "-")
            guard bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]), start >= 0, end >= start, end < bytes.count else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse));return
            }
            headers["Content-Range"] = "bytes \(start)-\(end)/\(bytes.count)"
            bytes = bytes.subdata(in: start..<(end + 1)); headers["Content-Length"] = String(bytes.count); status = 206
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes); client?.urlProtocolDidFinishLoading(self)
    }
    // Requests that already finished are stopped too, sometimes during the next test.
    override func stopLoading() { stopped?(); stopped = nil }
}
