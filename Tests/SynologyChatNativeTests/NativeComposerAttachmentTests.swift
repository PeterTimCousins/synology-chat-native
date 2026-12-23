import AppKit
import ImageIO
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeComposerAttachmentTests:XCTestCase {
    private func pasteboard() -> NSPasteboard {
        let value = NSPasteboard(name:.init("native-attachment-test-"+UUID().uuidString))
        addTeardownBlock { value.clearContents() };return value
    }
    private func bitmap(_ format:NSBitmapImageRep.FileType = .png, fill: UInt8 = 120) throws -> Data {
        let value = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:3,pixelsHigh:2,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        value.bitmapData?.initialize(repeating:fill,count:value.bytesPerRow*value.pixelsHigh)
        return try XCTUnwrap(value.representation(using:format,properties:[:]))
    }
    private func files(_ names:[String],on board:NSPasteboard) {
        board.clearContents()
        board.writeObjects(names.map { name in
            let item = NSPasteboardItem();item.setString(URL(fileURLWithPath:"/private/tmp/"+name).absoluteString,forType:.fileURL)
            item.setString("Do not insert file paths into text",forType:.string);return item
        })
    }
    private func model() throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference:false)
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Peter","type":"anonymous","encrypted":false,"unread":0}"#.utf8))]
        model.selection = 93;model.connected = true;model.liveStatus = .live;model.draft = "Synthetic image caption"
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    private func root() throws -> ChatPost {
        try JSONDecoder().decode(ChatPost.self,from:Data(#"{"post_id":1,"channel_id":93,"creator_id":10,"message":"Synthetic root","type":"normal","create_at":1000}"#.utf8))
    }
    func testReaderPasteRequiresCurrentFocusedDestinationAndPreservesDraft() throws {
        let model = try model()
        let board = pasteboard()
        files(["Reader paste.txt"], on: board)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NativeTimelineScrollView()
        let document = NativeVirtualTimeline.Document()
        scroll.documentView = document
        window.contentView = scroll
        let original = scroll.nextResponder
        let paste = scroll.attachmentPaste
        paste.configure(model: model, inThread: false, enabled: true)
        paste.attach(to: scroll)
        XCTAssertTrue(window.makeFirstResponder(document))
        XCTAssertTrue(window.firstResponder === document)
        paste.pasteAttachments(from: board)
        XCTAssertEqual(model.attachmentBatch?.channelID, 93)
        XCTAssertNil(model.attachmentBatch?.rootID)
        model.dismissAttachmentBatch()
        XCTAssertEqual(model.draft, "Synthetic image caption")

        let source = "\u{FEFF}let source = \"😀\"\r\n"
        board.clearContents()
        board.setString(source, forType: .string)
        paste.pasteAttachments(from: board)
        XCTAssertEqual(Data(try XCTUnwrap(model.pastedSnippet).draft.content.utf8), Data(source.utf8))
        model.pastedSnippet = nil
        files(["Reader paste.txt"], on: board)

        model.threadRoot = try root()
        paste.pasteAttachments(from: board)
        XCTAssertNotNil(model.attachmentBatch)
        XCTAssertNil(model.attachmentBatch?.rootID, "Pasting into the conversation does not reach the thread beside it")
        model.dismissAttachmentBatch()
        paste.configure(model: model, inThread: true, enabled: true)
        paste.pasteAttachments(from: board)
        XCTAssertEqual(model.attachmentBatch?.rootID, 1)
        model.dismissAttachmentBatch()

        XCTAssertTrue(window.makeFirstResponder(nil))
        paste.pasteAttachments(from: board)
        XCTAssertNil(model.attachmentBatch)
        XCTAssertTrue(window.makeFirstResponder(document))
        XCTAssertTrue(window.firstResponder === document)
        model.threadRoot = nil
        paste.pasteAttachments(from: board)
        XCTAssertNil(model.attachmentBatch)
        paste.configure(model: model, inThread: false, enabled: false)
        paste.pasteAttachments(from: board)
        XCTAssertNil(model.attachmentBatch)
        paste.attach(to: nil)
        XCTAssertTrue(scroll.nextResponder === original)
    }

    func testPastedSnippetUsesExactUTF8AndLeavesExistingDraftsAlone() throws {
        let model = try model()
        model.snippetDrafts["93:0"] = NativeSnippetDraft(filename: "Notes.txt", content: "Existing snippet")
        let text = "e\u{301}\r\n" + String(repeating: "x", count: NativeSnippetDraft.maximumBytes - 6)
        XCTAssertEqual(text.utf8.count, NativeSnippetDraft.maximumBytes - 1)
        model.reviewPastedText(text, inThread: false)
        let pasted = try XCTUnwrap(model.pastedSnippet)
        XCTAssertEqual(pasted.channelID, 93)
        XCTAssertNil(pasted.rootID)
        XCTAssertTrue(text.utf8.elementsEqual(pasted.draft.content.utf8))
        XCTAssertNotNil(pasted.draft.filename.range(of: #"^Pasted Text \d{4}-\d{2}-\d{2} \d{2}-\d{2}-\d{2}$"#, options: .regularExpression))
        model.reviewPastedText("Second paste", inThread: false)
        XCTAssertEqual(model.pastedSnippet?.id, pasted.id)
        model.threadRoot = try root()
        XCTAssertNil(model.pastedSnippet)
        model.reviewPastedText("Reply snippet", inThread: true)
        XCTAssertEqual(model.pastedSnippet?.rootID, 1)
        model.threadRoot = nil
        XCTAssertNil(model.pastedSnippet)
        XCTAssertEqual(model.draft, "Synthetic image caption")
        XCTAssertEqual(model.snippetDrafts["93:0"]?.content, "Existing snippet")
    }

    func testTextAtOrAbovePasteLimitBecomesCancellableExactFile() async throws {
        let model = try model()
        model.threadRoot = try root()
        model.replyDraft = "Unsent reply"
        let limit = String(repeating: "é", count: NativeSnippetDraft.maximumBytes / 2)
        for text in [limit, limit + "x"] {
            model.reviewPastedText(text, inThread: true)
            await model.composerAttachmentTask?.value
            let batch = try XCTUnwrap(model.attachmentBatch)
            let file = try XCTUnwrap(batch.items.first?.localFile)
            XCTAssertEqual(batch.rootID, 1)
            XCTAssertTrue(file.lastPathComponent.hasPrefix("Pasted Text "))
            XCTAssertEqual(try Data(contentsOf: file), Data(text.utf8))
            XCTAssertNil(model.pastedSnippet)
            model.dismissAttachmentBatch()
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(model.replyDraft, "Unsent reply")
        }
    }

    func testPastedTextMultipartMarksOnlyThePlaintextFileAsText() throws {
        let value = NativeSnippetDraft(filename: NativePastedSnippet.filename(), content: "e\u{301}\r\nline two")
        let file = try value.writeTemporary()
        defer { NativeSnippetTemporaryFiles.shared.remove(file) }
        for (key, type) in [(nil as Data?, "text/plain"), (Data(repeating: 42, count: 32), "application/octet-stream")] {
            let post = try ChatMultipartBody.preparePost(file: file, channelID: 93, caption: "", connectionID: "fixture",
                                                        threadID: 1, boundary: "paste-test", limitBytes: 4096,
                                                        encryptionKey: key, fileType: .plainText)
            defer { NativeSnippetTemporaryFiles.shared.remove(post.body) }
            let data = try Data(contentsOf: post.body)
            XCTAssertNotNil(data.range(of: Data(("Content-Type: " + type + "\r\n\r\n").utf8)))
            XCTAssertEqual(data.range(of: Data(value.content.utf8)) != nil, key == nil)
            XCTAssertEqual(data.range(of: Data(value.filename.utf8)) != nil, key == nil)
        }
    }

    func testReaderTextPasteRequiresCurrentReadableOrdinaryChannel() throws {
        let model = try model()
        model.reviewPastedText("", inThread: false)
        XCTAssertNil(model.pastedSnippet)
        model.reviewPastedText("Missing thread", inThread: true)
        XCTAssertNil(model.pastedSnippet)
        model.reviewPastedText("Close with channel", inThread: false)
        XCTAssertNotNil(model.pastedSnippet)
        model.selection = nil
        XCTAssertNil(model.pastedSnippet)
        model.channels = [try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":94,"name":"Encrypted","type":"private","encrypted":true,"unread":0}"#.utf8))]
        model.selection = 94
        model.reviewPastedText("Encrypted channel", inThread: false)
        XCTAssertNil(model.pastedSnippet)
        XCTAssertNil(model.attachmentBatch)
    }

    func testLateFilePickerCannotReopenOrRetargetAnAttachmentReview() async throws {
        let model = try model()
        let first = URL(fileURLWithPath: "/tmp/Picker first.txt")
        let next = URL(fileURLWithPath: "/tmp/Picker replacement.txt")
        let late = URL(fileURLWithPath: "/tmp/Picker late.txt")
        model.stageAttachments([first])
        await model.chooseAttachment { panel in
            XCTAssertTrue(panel.allowsMultipleSelection)
            model.dismissAttachmentBatch()
            return [late]
        }
        XCTAssertNil(model.attachmentBatch)

        model.threadRoot = try root()
        model.replyDraft = "Reply caption"
        model.stageAttachments([first], inThread: true)
        await model.chooseAttachment(inThread: true) { _ in
            model.dismissAttachmentBatch()
            model.stageAttachments([next], inThread: true)
            return [late]
        }
        XCTAssertEqual(model.attachmentBatch?.items.compactMap(\.localFile), [next])
        XCTAssertEqual(model.attachmentBatch?.items.first?.caption, "Reply caption")
        await model.chooseAttachment(inThread: true) { _ in [next, first] }
        XCTAssertEqual(model.attachmentBatch?.items.compactMap(\.localFile), [next, first])
        XCTAssertEqual(model.draft, "Synthetic image caption")
    }

    func testScreenshotStagesPrivateReviewAndDoesNotChangeDraft() async throws {
        let m = try model(),data = try bitmap();let draft = m.draft
        m.captureScreenshot(capture:{data});await m.composerAttachmentTask?.value
        let batch = try XCTUnwrap(m.attachmentBatch),file = try XCTUnwrap(batch.items.first?.localFile)
        XCTAssertNotNil(file.lastPathComponent.range(of:#"^Pasted Screenshot \d{4}-\d{2}-\d{2} \d{2}-\d{2}-\d{2}\.png$"#,options:.regularExpression));XCTAssertTrue(m.ownsScreenshot(file));XCTAssertEqual(try Data(contentsOf:file),data);XCTAssertEqual(batch.originalCaption,draft);XCTAssertEqual(m.draft,draft);XCTAssertFalse(m.capturingScreenshot)
        XCTAssertEqual(try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile,true)
        m.dismissAttachmentBatch();XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }
    func testRemovingCaptureReleasesOnlyItsGeneratedFileAndPreservesSavedCopy() async throws {
        let model = try model(), data = try bitmap()
        model.captureScreenshot(capture: { data })
        await model.composerAttachmentTask?.value
        let batch = try XCTUnwrap(model.attachmentBatch)
        let capture = try XCTUnwrap(batch.items.first)
        let file = try XCTUnwrap(capture.localFile)
        let folder = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = folder.appendingPathComponent("Saved copy.png")
        let copied = try await model.saveScreenshotCopy(itemID: capture.id, chooseDestination: { _ in saved })
        XCTAssertTrue(copied)
        model.stageAttachments([saved])
        let savedItem = try XCTUnwrap(batch.items.last)
        XCTAssertEqual(savedItem.localFile, saved)

        model.removeAttachment(capture.id, from: batch)
        XCTAssertEqual(batch.items.map(\.id), [savedItem.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(model.ownsScreenshot(file))
        model.removeAttachment(savedItem.id, from: batch)
        XCTAssertTrue(batch.items.isEmpty)
        model.dismissAttachmentBatch()
        XCTAssertEqual(try Data(contentsOf: saved), data)
        XCTAssertEqual(model.draft, "Synthetic image caption")
    }

    func testScreenshotThreadReviewKeepsMainDraftAndRoot() async throws {
        let m = try model(),data = try bitmap();m.threadRoot = try root();m.replyDraft = "Thread screenshot caption"
        m.captureScreenshot(inThread:true,capture:{data});await m.composerAttachmentTask?.value
        XCTAssertEqual(m.attachmentBatch?.rootID,1);XCTAssertEqual(m.attachmentBatch?.originalCaption,"Thread screenshot caption");XCTAssertEqual(m.draft,"Synthetic image caption")
    }
    func testRetakeReplacesOnlyTheReviewedScreenshotPreservingCaptionIdentityAndDestination() async throws {
        for thread in [false, true] {
            let m = try model(), first = try bitmap(), second = try bitmap(fill: 200)
            if thread { m.threadRoot = try root(); m.replyDraft = "Reply draft" }
            m.captureScreenshot(inThread: thread, capture: { first })
            await m.composerAttachmentTask?.value
            let batch = try XCTUnwrap(m.attachmentBatch), item = try XCTUnwrap(batch.items.first)
            let original = try XCTUnwrap(item.localFile)
            let extra = URL(fileURLWithPath: "/private/tmp/extra-test.txt")
            m.stageAttachments([extra], inThread: thread)
            batch.caption(item.id, text: "Edited caption")
            let identifiers = batch.items.map(\.id)
            m.captureScreenshot(inThread: thread, replacing: item.id, capture: { second })
            await m.composerAttachmentTask?.value
            let replacement = try XCTUnwrap(batch.items.first?.localFile)
            XCTAssertTrue(m.attachmentBatch === batch)
            XCTAssertEqual(batch.items.map(\.id), identifiers)
            XCTAssertEqual(batch.items.map(\.caption), ["Edited caption", ""])
            XCTAssertEqual(batch.items.last?.localFile, extra)
            XCTAssertEqual(batch.rootID, thread ? 1 : nil)
            XCTAssertEqual(batch.originalCaptionItemID, item.id)
            XCTAssertEqual(m.draft, "Synthetic image caption")
            if thread { XCTAssertEqual(m.replyDraft, "Reply draft") }
            XCTAssertNotEqual(original, replacement)
            XCTAssertEqual(try Data(contentsOf: replacement), second)
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
            XCTAssertEqual(batch.sentCount, 0)
            m.dismissAttachmentBatch()
            XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.path))
        }
    }

    func testCropAtOriginalResolutionKeepsTheSelectedTopLeftPixels() async throws {
        // A thumbnail cannot retain this one-pixel-wide stripe at x = 1401.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1500, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        bytes.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        for y in 0..<4 {
            let pixel = bytes.advanced(by: y * bitmap.bytesPerRow + 1401 * 4)
            pixel[y == 0 ? 0 : 2] = 255
            pixel[3] = 255
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let file = try NativeComposerAttachmentReader.writeImage(png, format: "png", kind: .screenshot)
        defer { NativeComposerAttachmentReader.removeGeneratedFile(file) }
        let preview = try await NativeScreenshotCrop.preview(file)
        XCTAssertEqual(preview.pixels.width, 1500)
        XCTAssertLessThan(preview.image.width, 1500)
        let crop = try await NativeScreenshotCrop.render(file, rect: CGRect(x: 1401, y: 0, width: 1, height: 2))
        let result = try XCTUnwrap(NSBitmapImageRep(data: crop))
        XCTAssertEqual(result.pixelsWide, 1)
        XCTAssertEqual(result.pixelsHigh, 2)
        let first = try XCTUnwrap(result.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        let second = try XCTUnwrap(result.colorAt(x: 0, y: 1)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(first.redComponent, 0.95)
        XCTAssertLessThan(first.blueComponent, 0.05)
        XCTAssertGreaterThan(second.blueComponent, 0.95)
    }

    func testCropSelectionClampsReverseDragAndRoundsToCoverEdgePixels() {
        let size = CGSize(width: 900, height: 600), view = CGSize(width: 300, height: 200)
        XCTAssertEqual(NativeScreenshotCrop.selection(from: CGPoint(x: 325, y: 183.2),
            to: CGPoint(x: 1.5, y: -10), in: view, pixels: size), CGRect(x: 4, y: 0, width: 896, height: 550))
        XCTAssertNil(NativeScreenshotCrop.selection(from: .zero, to: .zero, in: view, pixels: size))
    }

    func testCropPreservesOfflineReplyCaptionAndRejectsStaleReview() async throws {
        let m = try model(), png = try bitmap()
        m.threadRoot = try root()
        m.replyDraft = "Unsent reply"
        m.captureScreenshot(inThread: true, capture: { png })
        await m.composerAttachmentTask?.value
        let batch = try XCTUnwrap(m.attachmentBatch), item = try XCTUnwrap(batch.items.first)
        let original = try XCTUnwrap(item.localFile)
        let target = NativeScreenshotCrop.Target(id: item.id, file: original)
        batch.caption(item.id, text: "Edited caption")
        m.liveStatus = .offline
        m.cropScreenshot(target, to: CGRect(x: 2, y: 1, width: 2, height: 1))
        await m.composerAttachmentTask?.value
        XCTAssertNotNil(batch.validationError)
        XCTAssertEqual(batch.items.first?.localFile, original)
        m.cropScreenshot(target, to: CGRect(x: 1, y: 0, width: 2, height: 2))
        await m.composerAttachmentTask?.value
        let cropped = try XCTUnwrap(batch.items.first?.localFile)
        XCTAssertNotEqual(cropped, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(batch.rootID, 1)
        XCTAssertEqual(batch.items.first?.caption, "Edited caption")
        XCTAssertEqual(batch.originalCaptionItemID, item.id)
        XCTAssertEqual(m.replyDraft, "Unsent reply")
        XCTAssertEqual(m.draft, "Synthetic image caption")
        m.cropScreenshot(target, to: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertNil(m.composerAttachmentTask)
        XCTAssertEqual(batch.items.first?.localFile, cropped)
        m.dismissAttachmentBatch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cropped.path))
    }

    func testCancelledAndFailedRetakesKeepOriginalScreenshotReadyToSend() async throws {
        let m = try model(), data = try bitmap()
        m.captureScreenshot(capture: { data }); await m.composerAttachmentTask?.value
        let batch = try XCTUnwrap(m.attachmentBatch), item = try XCTUnwrap(batch.items.first)
        let file = try XCTUnwrap(item.localFile)
        for cancel in [true, false] {
            m.captureScreenshot(replacing: item.id, capture: { cancel ? nil : Data("invalid".utf8) })
            await m.composerAttachmentTask?.value
            XCTAssertEqual(batch.items.first?.localFile, file)
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertEqual(batch.validationError == nil, cancel)
            XCTAssertFalse(m.capturingScreenshot)
            XCTAssertTrue(batch.canSend)
        }
    }

    func testClosingReviewDuringRetakeCancelsLateCaptureAndPreservesNewBatch() async throws {
        let m = try model(), data = try bitmap(), gate = ScreenshotCaptureTestGate()
        m.captureScreenshot(capture: { data }); await m.composerAttachmentTask?.value
        let batch = try XCTUnwrap(m.attachmentBatch), item = try XCTUnwrap(batch.items.first)
        let started = expectation(description: "Retake started")
        m.captureScreenshot(replacing: item.id, capture: { started.fulfill(); return try await gate.capture() })
        let task = m.composerAttachmentTask
        await fulfillment(of: [started], timeout: 2)
        m.dismissAttachmentBatch()
        XCTAssertFalse(m.capturingScreenshot)
        let other = URL(fileURLWithPath: "/private/tmp/separate-test.txt")
        m.stageAttachments([other])
        await gate.finish(data); await task?.value
        XCTAssertEqual(m.attachmentBatch?.items.compactMap(\.localFile), [other])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(item.localFile).path))
        XCTAssertFalse(m.uploading)
    }

    func testCancelledSelectionAndFailedCaptureSendNothing() async throws {
        let m = try model();m.captureScreenshot(capture:{nil});await m.composerAttachmentTask?.value
        XCTAssertNil(m.attachmentBatch);XCTAssertNil(m.error);XCTAssertFalse(m.preparingComposerAttachment);XCTAssertEqual(m.draft,"Synthetic image caption")
        m.captureScreenshot(capture:{throw ChatTransferError(message:"Synthetic capture error")});await m.composerAttachmentTask?.value
        XCTAssertNil(m.attachmentBatch);XCTAssertEqual(m.error,"Synthetic capture error");XCTAssertFalse(m.capturingScreenshot)
    }
    func testScreenshotCancelDestinationSignoutAndThreadClosePreventLateStaging() async throws {
        for change in 0..<4 {
            let m = try model(),data = try bitmap(),gate = ScreenshotCaptureTestGate(),started = expectation(description:"Capture started")
            if change == 3 {m.threadRoot = try root()}
            m.captureScreenshot(inThread:change == 3,capture:{started.fulfill();return try await gate.capture()})
            let running = m.composerAttachmentTask;await fulfillment(of:[started],timeout:2)
            XCTAssertTrue(m.capturingScreenshot)
            switch change {case 0:m.cancelScreenshotCapture();case 1:m.selection = 94;case 2:m.signOutLocally();default:m.closeThread()}
            await gate.finish(data);await running?.value
            XCTAssertNil(m.attachmentBatch);XCTAssertFalse(m.preparingComposerAttachment);XCTAssertFalse(m.capturingScreenshot)
        }
    }
    func testMalformedScreenshotRejectedBeforeAttachmentReview() async throws {
        let m = try model();m.captureScreenshot(capture:{Data("invalid image".utf8)});await m.composerAttachmentTask?.value
        XCTAssertNil(m.attachmentBatch);XCTAssertNotNil(m.error);XCTAssertFalse(m.capturingScreenshot)
        XCTAssertThrowsError(try NativeComposerAttachmentReader.writeImage(Data("invalid image".utf8),format:"png",kind:.screenshot))
    }
    func testScreenshotCopyIsByteEqualAndDoesNotUploadOrRemoveReview() async throws {
        let m = try model(),data = try bitmap();m.captureScreenshot(capture:{data});await m.composerAttachmentTask?.value
        let batch = try XCTUnwrap(m.attachmentBatch),item = try XCTUnwrap(batch.items.first),source = try XCTUnwrap(item.localFile)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".png");defer {try? FileManager.default.removeItem(at:destination)}
        let saved = try await m.saveScreenshotCopy(itemID:item.id,chooseDestination:{_ in destination})
        XCTAssertTrue(saved);XCTAssertEqual(try Data(contentsOf:destination),data);XCTAssertTrue(FileManager.default.fileExists(atPath:source.path));XCTAssertEqual(batch.items.first?.state,.queued);XCTAssertEqual(batch.sentCount,0)
        m.dismissAttachmentBatch();XCTAssertFalse(FileManager.default.fileExists(atPath:source.path));XCTAssertEqual(try Data(contentsOf:destination),data)
    }
    func testScreenshotSaveCancelAndChangedReviewPreserveDestination() async throws {
        for change in 0..<3 {
            let m = try model(),data = try bitmap();m.captureScreenshot(capture:{data});await m.composerAttachmentTask?.value
            let item = try XCTUnwrap(m.attachmentBatch?.items.first),destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".png"),original = Data("keep existing destination".utf8)
            try original.write(to:destination);defer {try? FileManager.default.removeItem(at:destination)}
            do {
                let saved = try await m.saveScreenshotCopy(itemID:item.id,chooseDestination:{_ in
                    if change == 0 {return nil};if change == 1 {m.selection = 94} else {m.dismissAttachmentBatch()};return destination
                });XCTAssertFalse(saved);XCTAssertEqual(change,0)
            } catch is CancellationError {XCTAssertNotEqual(change,0)}
            XCTAssertEqual(try Data(contentsOf:destination),original)
        }
    }
    func testScreenshotCopyAtomicallyReplacesRegularFileAndRejectsLinksOrSelf() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false);defer {try? FileManager.default.removeItem(at:folder)}
        let source = folder.appendingPathComponent("source.png"),destination = folder.appendingPathComponent("copy.png"),link = folder.appendingPathComponent("link.png"),data = try bitmap()
        try data.write(to:source);try Data("old".utf8).write(to:destination)
        let staged = try NativeScreenshotCopy.stage(source,to:destination);try NativeScreenshotCopy.commit(staged,to:destination);XCTAssertEqual(try Data(contentsOf:destination),data)
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:destination)
        XCTAssertThrowsError(try NativeScreenshotCopy.stage(source,to:link));XCTAssertEqual(try Data(contentsOf:destination),data)
        XCTAssertThrowsError(try NativeScreenshotCopy.stage(source,to:source));XCTAssertEqual(try Data(contentsOf:source),data)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath:folder.path).contains {$0.hasPrefix(".native-chat-screenshot-save-")})
    }
    func testFileReferencesTakePriorityOverTextAndKeepMultipleFiles() {
        let board = pasteboard();files(["a.txt","b.txt"],on:board)
        XCTAssertTrue(NativeComposerAttachmentReader.hasAttachment(board))
        guard case .files(let urls) = NativeComposerAttachmentReader.read(board) else { return XCTFail("Files were not recognized") }
        XCTAssertEqual(urls.map(\.lastPathComponent),["a.txt","b.txt"])
    }
    func testOrdinaryTextAndWebURLsStayTextAndPromisesDoNotBecomePaths() {
        let board = pasteboard();board.setString("https://example.invalid/ordinary text",forType:.string)
        XCTAssertFalse(NativeComposerAttachmentReader.hasAttachment(board))
        guard case .none = NativeComposerAttachmentReader.read(board) else { return XCTFail("Text was captured as an attachment") }
        board.clearContents();board.setString("public.png",forType:NativeComposerAttachmentReader.promiseTypes[0])
        guard case .invalid = NativeComposerAttachmentReader.read(board) else { return XCTFail("Unsupported promise accepted") }
        board.clearContents();board.setString("https://example.invalid/private",forType:.fileURL)
        guard case .invalid = NativeComposerAttachmentReader.read(board) else { return XCTFail("Remote file URL accepted") }
    }
    func testPNGIsPreservedByteForByteWithPrivateTemporaryPermissionsAndCleanup() throws {
        let data = try bitmap();let board = pasteboard();board.setData(data,forType:.png)
        guard case .image(let extracted,let format) = NativeComposerAttachmentReader.read(board) else { return XCTFail("PNG not recognized") }
        XCTAssertEqual(extracted,data);XCTAssertEqual(format,"png")
        let file = try NativeComposerAttachmentReader.writeImage(extracted,format:format)
        XCTAssertEqual(try Data(contentsOf:file),data)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue,0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:file.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber)?.intValue,0o700)
        NativeComposerAttachmentReader.removeGeneratedFile(file);XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }
    func testOnlyRecordedFilesAreRemovedWhateverTheirName() throws {
        let date = Date(timeIntervalSince1970: 1_000), data = try bitmap()
        let picture = try NativeComposerAttachmentReader.writeImage(data, format: "png", date: date, number: 3)
        XCTAssertEqual(picture.lastPathComponent, NativeComposerAttachmentReader.pictureName(.picture, date: date, number: 3) + ".png")
        XCTAssertTrue(picture.lastPathComponent.hasSuffix(" 3.png"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-chat-paste-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let lookalike = folder.appendingPathComponent(picture.lastPathComponent)
        try data.write(to: lookalike)
        NativeComposerAttachmentReader.removeGeneratedFile(lookalike)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lookalike.path), "A name does not make a file ours")
        NativeComposerAttachmentReader.removeGeneratedFile(picture)
        XCTAssertFalse(FileManager.default.fileExists(atPath: picture.path))
    }
    func testTIFFConvertsToPNGWithoutChangingPixelDimensionsAndMalformedDataFails() throws {
        let file = try NativeComposerAttachmentReader.writeImage(bitmap(.tiff),format:"tiff")
        defer { NativeComposerAttachmentReader.removeGeneratedFile(file) }
        XCTAssertEqual(file.pathExtension,"png")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(Data(contentsOf:file) as CFData,nil))
        let values = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any])
        XCTAssertEqual((values[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,3)
        XCTAssertEqual((values[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,2)
        XCTAssertThrowsError(try NativeComposerAttachmentReader.writeImage(Data("Not an image".utf8),format:"png"))
        XCTAssertThrowsError(try NativeComposerAttachmentReader.writeImage(bitmap(.tiff),format:"png"))
    }
    func testActualComposerConsumerDoesNotInsertPathsOrChangeTextSelection() {
        let board = pasteboard();files(["a.txt","b.txt"],on:board)
        let view = NativeComposerText.ComposerTextView(frame:NSRect(x:0,y:0,width:300,height:80))
        view.isEditable = true;view.string = "Keep this draft 👀";view.setSelectedRange(NSRange(location:5,length:4))
        var received:[URL] = []
        view.onAttachmentInput = { if case .files(let urls) = $0 { received = urls } }
        XCTAssertEqual(view.attachmentDragOperation(board),.copy)
        XCTAssertTrue(view.consumeAttachment(board));XCTAssertEqual(received.count,2)
        XCTAssertEqual(view.string,"Keep this draft 👀");XCTAssertEqual(view.selectedRange(),NSRange(location:5,length:4))
        view.isEditable = false;XCTAssertEqual(view.attachmentDragOperation(board),[])
        view.isEditable = true;view.onAttachmentInput = nil;XCTAssertEqual(view.attachmentDragOperation(board),[])
        let text = pasteboard();text.setString("Plain text",forType:.string);XCTAssertFalse(view.consumeAttachment(text))
    }

    func testRetiredConversationAndReplyComposersCannotStagePastedOrDroppedFiles() throws {
        let model = try model()
        let otherChannel = try JSONDecoder().decode(ChatChannel.self, from: Data(#"{"channel_id":94,"name":"Other","type":"anonymous","encrypted":false,"unread":0}"#.utf8))
        model.channels.append(otherChannel)
        let originalRoot = try root()
        let otherRoot = try JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":2,"channel_id":93,"creator_id":10,"message":"Other root","type":"normal","create_at":2000}"#.utf8))
        let board = pasteboard()
        files(["Synthetic.txt"], on: board)
        let drag = SyntheticFileDraggingInfo(board)
        drag.draggingSourceOperationMask = .copy

        func composer(in view: NSView) -> NativeComposerText.ComposerTextView? {
            if let editor = view as? NativeComposerText.ComposerTextView { return editor }
            return view.subviews.lazy.compactMap(composer).first
        }
        for isReply in [false, true] {
            model.selection = 93
            model.threadRoot = isReply ? originalRoot : nil
            let host = NSHostingView(rootView: NativeAutocompleteComposer(model: model, channelID: 93,
                rootID: isReply ? originalRoot.id : nil, text: .constant("Keep draft"),
                selection: .constant(NSRange(location: 0, length: 0)), focused: .constant(false),
                label: "Test composer", onAttachmentInput: { model.receiveComposerAttachment($0, inThread: isReply) }))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 120),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            let editor = try XCTUnwrap(composer(in: host))
            XCTAssertTrue(editor.consumeAttachment(board))
            XCTAssertEqual(model.attachmentBatch?.channelID, 93)
            XCTAssertEqual(model.attachmentBatch?.rootID, isReply ? originalRoot.id : nil)
            model.dismissAttachmentBatch()
            XCTAssertEqual(editor.draggingEntered(drag), .copy)
            XCTAssertTrue(editor.prepareForDragOperation(drag))
            if isReply { model.threadRoot = otherRoot } else { model.selection = otherChannel.id }
            XCTAssertFalse(editor.acceptsInput())
            XCTAssertEqual(editor.draggingUpdated(drag), [])
            XCTAssertFalse(editor.prepareForDragOperation(drag))
            XCTAssertFalse(editor.performDragOperation(drag))
            XCTAssertNil(model.attachmentBatch)
            model.dismissAttachmentBatch()
            XCTAssertTrue(editor.consumeAttachment(board))
            XCTAssertNil(model.attachmentBatch)
            for action in [#selector(NSText.paste(_:)), #selector(NSTextView.pasteAsPlainText(_:))] {
                XCTAssertFalse(editor.validateUserInterfaceItem(NSMenuItem(title: "Paste", action: action, keyEquivalent: "")))
            }
            XCTAssertFalse(editor.readSelection(from: board, type: .string))
            XCTAssertEqual(editor.string, "Keep draft")
            model.dismissAttachmentBatch()
        }
    }
    func testRichTextWithAnImagePreviewPastesTextButDropsTheImage() throws {
        let board = pasteboard(), item = NSPasteboardItem()
        let data = try bitmap()
        item.setData(data, forType: .png)
        item.setData(Data(#"{\rtf1 Preview}"#.utf8), forType: .rtf)
        item.setString("Budget\u{00a0}notes\r\nQ4", forType: .string)
        XCTAssertTrue(board.writeObjects([item]))
        let view = NativeComposerText.ComposerTextView(frame: .zero)
        view.isRichText = false
        view.string = "Replace"
        view.selectAll(nil)
        var images: [Data] = []
        view.onAttachmentInput = { if case .image(let bytes, _) = $0 { images.append(bytes) } }
        XCTAssertTrue(view.consumeAttachment(board))
        XCTAssertEqual(view.string, "Budget notes\nQ4")
        XCTAssertTrue(images.isEmpty)
        let drag = SyntheticFileDraggingInfo(board)
        drag.draggingSourceOperationMask = .copy
        XCTAssertTrue(view.performDragOperation(drag))
        XCTAssertEqual(images, [data])
        XCTAssertEqual(view.string, "Budget notes\nQ4")
    }

    func testRichTextPreviewNeverSuppressesAFilePromiseOrMultipleItems() throws {
        let image = try bitmap()
        func classify(_ formats: [NSPasteboard.PasteboardType], secondItem: Bool = false) throws -> NativeComposerAttachmentReader.PasteContent {
            let board = pasteboard(), item = NSPasteboardItem()
            for type in formats {
                if type == .png { item.setData(image, forType: type) }
                else { item.setString("Sample", forType: type) }
            }
            let other = NSPasteboardItem()
            other.setData(image, forType: .png)
            XCTAssertTrue(board.writeObjects(secondItem ? [item, other] : [item]))
            return NativeComposerAttachmentReader.pasteContent(board)
        }
        XCTAssertEqual(try classify([.png, .rtf]), .richTextWithImage)
        XCTAssertEqual(try classify([.string, .rtf, .png]), .richTextWithImage)
        XCTAssertEqual(try classify([.png, .string, .rtf]), .richTextWithImage)
        XCTAssertEqual(try classify([.string, .html, .png]), .attachment)
        XCTAssertEqual(try classify([.png, .rtf, .string, .fileURL]), .attachment)
        for promise in NativeComposerAttachmentReader.promiseTypes {
            let promised = pasteboard()
            promised.declareTypes([promise, .string, .rtf, .png], owner: nil)
            XCTAssertNotNil(promised.availableType(from: [promise]))
            XCTAssertEqual(NativeComposerAttachmentReader.pasteContent(promised), .attachment)
        }
        XCTAssertEqual(try classify([.string, .rtf, .png], secondItem: true), .attachment)
        XCTAssertEqual(try classify([.rtf, .string]), .standard)
    }

    func testFocusedReaderOffersRichTextAsASnippetWithoutStagingItsImage() throws {
        let model = try model()
        let board = pasteboard(), item = NSPasteboardItem()
        let content = "Budget\u{00a0}notes\r\nQ4"
        item.setString(content, forType: .string)
        item.setData(Data(#"{\rtf1 Preview}"#.utf8), forType: .rtf)
        item.setData(try bitmap(), forType: .png)
        XCTAssertTrue(board.writeObjects([item]))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NativeTimelineScrollView()
        let document = NativeVirtualTimeline.Document()
        scroll.documentView = document
        window.contentView = scroll
        scroll.attachmentPaste.configure(model: model, inThread: false, enabled: true)
        scroll.attachmentPaste.attach(to: scroll)
        XCTAssertTrue(window.makeFirstResponder(document))
        scroll.attachmentPaste.pasteAttachments(from: board)
        XCTAssertEqual(model.pastedSnippet?.draft.content, content)
        XCTAssertNil(model.composerAttachmentTask)
        XCTAssertNil(model.attachmentBatch)
        XCTAssertEqual(model.draft, "Synthetic image caption")
    }

    func testPasteAndMatchStyleUsesExplicitTextWhileOrdinaryPasteStagesTheImage() throws {
        let board = pasteboard(), item = NSPasteboardItem()
        let data = try bitmap()
        let text = "first 👩🏽‍💻\ncafe\u{301}"
        item.setData(data, forType: .png)
        item.setString(text, forType: .string)
        XCTAssertTrue(board.writeObjects([item]))
        let view = NativeComposerText.ComposerTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        view.isRichText = false
        view.string = "Replace this"
        view.selectAll(nil)
        var staged: [Data] = []
        view.onAttachmentInput = { if case .image(let bytes, _) = $0 { staged.append(bytes) } }
        XCTAssertTrue(view.consumeAttachment(board))
        XCTAssertEqual(staged, [data])
        XCTAssertEqual(view.string, "Replace this")
        XCTAssertTrue(view.consumeAttachment(board, asPlainText: true))
        XCTAssertEqual(staged, [data])
        XCTAssertTrue(view.string.utf8.elementsEqual(text.utf8))
        view.isEditable = false
        XCTAssertTrue(view.consumeAttachment(board, asPlainText: true))
        XCTAssertTrue(view.consumeAttachment(board))
        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(view.string, text)
    }

    func testUndoAndRedoActionsPreserveHistoryWhileEditorIsReadOnly() throws {
        let view = NativeComposerText.ComposerTextView(frame: .zero)
        let undo = try XCTUnwrap(view.undoManager)
        undo.groupsByEvent = false
        view.string = "Before"
        undo.beginUndoGrouping()
        view.replaceWithUndo("After")
        undo.endUndoGrouping()
        view.isEditable = false
        view.undo(nil)
        XCTAssertEqual(view.string, "After")
        XCTAssertTrue(undo.canUndo)
        view.isEditable = true
        view.undo(nil)
        XCTAssertEqual(view.string, "Before")
        view.isEditable = false
        view.redo(nil)
        XCTAssertEqual(view.string, "Before")
        XCTAssertTrue(undo.canRedo)
        view.isEditable = true
        view.redo(nil)
        XCTAssertEqual(view.string, "After")
    }

    func testActualComposerDropRechecksCopyAndEditingStateAtRelease() throws {
        let board = pasteboard()
        let view = NativeComposerText.ComposerTextView(frame:NSRect(x:0,y:0,width:300,height:80))
        view.isEditable = true;view.string = "Retain this caption 👀"
        view.setSelectedRange(NSRange(location:7,length:4))
        let drag = SyntheticFileDraggingInfo(board)
        var deliveries = 0
        let receive: (NativeComposerAttachmentInput)->Void = { _ in deliveries += 1 }
        // Exercise both existing local files and an image without a file URL.
        for image in [false,true] {
            board.clearContents()
            if image { board.setData(try bitmap(),forType:.png) }
            else { files(["Synthetic.txt"],on:board) }
            view.onAttachmentInput = receive;view.isEditable = true
            drag.draggingSourceOperationMask = .copy
            XCTAssertEqual(view.draggingEntered(drag),.copy)
            XCTAssertTrue(view.prepareForDragOperation(drag))
            let before = deliveries
            drag.draggingSourceOperationMask = .move
            XCTAssertFalse(view.performDragOperation(drag))
            drag.draggingSourceOperationMask = .copy;view.isEditable = false
            XCTAssertFalse(view.performDragOperation(drag))
            view.isEditable = true;view.onAttachmentInput = nil
            XCTAssertFalse(view.performDragOperation(drag))
            XCTAssertEqual(deliveries,before)
            view.onAttachmentInput = receive
            XCTAssertTrue(view.performDragOperation(drag))
            XCTAssertEqual(deliveries,before+1)
            XCTAssertEqual(view.string,"Retain this caption 👀")
            XCTAssertEqual(view.selectedRange(),NSRange(location:7,length:4))
        }
    }
    func testModelFileIngestionStagesReviewWithoutSendingOrDeletingSourceFile() throws {
        let model = try model()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("native-user-source-test-"+UUID().uuidString+".txt")
        try Data("Synthetic source".utf8).write(to:file);defer { try? FileManager.default.removeItem(at:file) }
        model.receiveComposerAttachment(.files([file]))
        XCTAssertEqual(model.attachmentBatch?.items.first?.localFile,file);XCTAssertFalse(model.canSend);XCTAssertFalse(model.uploading)
        model.dismissAttachmentBatch();XCTAssertTrue(FileManager.default.fileExists(atPath:file.path));XCTAssertEqual(model.draft,"Synthetic image caption")
    }
    func testActualComposerConsumesAllRasterItemsWithoutChangingDraftOrSelection() async throws {
        let board = pasteboard(), png = try bitmap(), tiff = try bitmap(.tiff)
        let first = NSPasteboardItem(); first.setData(png, forType: .png)
        let second = NSPasteboardItem(); second.setData(tiff, forType: .tiff)
        XCTAssertTrue(board.writeObjects([first, second]))
        let model = try model()
        let view = NativeComposerText.ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))
        view.isEditable = true; view.string = model.draft
        let selection = NSRange(location: 3, length: 5); view.setSelectedRange(selection)
        view.onAttachmentInput = { model.receiveComposerAttachment($0) }
        XCTAssertTrue(view.consumeAttachment(board))
        await model.composerAttachmentTask?.value
        let items = try XCTUnwrap(model.attachmentBatch).items
        XCTAssertEqual(items.count, 2, "Every clipboard image must reach the review")
        let names = items.map { ($0.displayName as NSString).deletingPathExtension }
        XCTAssertNotNil(names[0].range(of: #"^Pasted Image \d{4}-\d{2}-\d{2} \d{2}-\d{2}-\d{2}$"#, options: .regularExpression))
        XCTAssertEqual(names[1], names[0] + " 2")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(items.first?.localFile)), png)
        XCTAssertEqual(view.string, "Synthetic image caption"); XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(model.draft, "Synthetic image caption"); XCTAssertFalse(model.uploading)
        let generated = items.compactMap(\.localFile)
        model.dismissAttachmentBatch()
        XCTAssertTrue(generated.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }
    func testMixedClipboardItemsKeepOrderAndPreferSavedFileRepresentation() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("native-paste-source-" + UUID().uuidString + ".txt")
        try Data("Synthetic local source".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let board = pasteboard(), png = try bitmap()
        let first = NSPasteboardItem(); first.setData(png, forType: .png)
        let second = NSPasteboardItem(); second.setString(source.absoluteString, forType: .fileURL)
        second.setData(Data("Invalid alternate raster must not be used".utf8), forType: .png)
        let third = NSPasteboardItem(); third.setData(try bitmap(.tiff), forType: .tiff)
        XCTAssertTrue(board.writeObjects([first, second, third]))
        let m = try model(); m.threadRoot = try root(); m.replyDraft = "Reply caption 🌍  "
        m.receiveComposerAttachment(NativeComposerAttachmentReader.read(board), inThread: true)
        await m.composerAttachmentTask?.value
        let batch = try XCTUnwrap(m.attachmentBatch)
        XCTAssertEqual(batch.items.count, 3); XCTAssertEqual(batch.rootID, 1)
        XCTAssertEqual(batch.items[1].localFile, source)
        XCTAssertEqual(batch.items.map(\.caption), ["Reply caption 🌍  ", "", ""])
        XCTAssertEqual(m.replyDraft, "Reply caption 🌍  "); XCTAssertEqual(m.draft, "Synthetic image caption")
        let generated = batch.items.compactMap(\.localFile).filter { $0 != source }
        XCTAssertEqual(generated.count, 2)
        m.closeThread()
        XCTAssertTrue(generated.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
    func testRasterPasteRejectsUnsupportedSiblingAndCompleteSelectionOverflow() throws {
        let png = try bitmap()
        for overflow in [false, true] {
            let board = pasteboard()
            var items: [NSPasteboardItem] = []
            for _ in 0..<(overflow ? 101 : 1) {
                let item = NSPasteboardItem(); item.setData(png, forType: .png); items.append(item)
            }
            if !overflow { let item = NSPasteboardItem(); item.setString("Keep whole selection", forType: .string); items.append(item) }
            XCTAssertTrue(board.writeObjects(items))
            guard case .invalid = NativeComposerAttachmentReader.read(board) else { return XCTFail("Partial clipboard selection accepted") }
        }
    }
    func testFailedRasterPreparationRemovesEarlierGeneratedImages() throws {
        let folder = FileManager.default.temporaryDirectory
        func generatedFolders() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("native-chat-paste-") })
        }
        let before = try generatedFolders()
        XCTAssertThrowsError(try NativeComposerAttachmentReader.prepare([.image(try bitmap(), "png"), .image(Data("Malformed second raster".utf8), "png")]))
        XCTAssertEqual(try generatedFolders(), before)
    }
    func testMultiRasterAppendOverflowPreservesExistingReviewAndCleansGeneratedFiles() async throws {
        let m = try model(), folder = FileManager.default.temporaryDirectory
        let existing = (0..<99).map { folder.appendingPathComponent("synthetic-existing-\($0).txt") }
        m.stageAttachments(existing)
        let batch = try XCTUnwrap(m.attachmentBatch), ids = batch.items.map(\.id)
        batch.caption(batch.items[0].id, text: "Keep edited caption")
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("native-chat-paste-") })
        let png = try bitmap()
        m.receiveComposerAttachment(.items([.image(png,"png"),.image(png,"png")]))
        await m.composerAttachmentTask?.value
        XCTAssertEqual(m.attachmentBatch?.id, batch.id); XCTAssertEqual(batch.items.map(\.id), ids)
        XCTAssertEqual(batch.items[0].caption, "Keep edited caption"); XCTAssertNotNil(m.error)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("native-chat-paste-") }), before)
        m.receiveComposerAttachment(.items([.image(png,"png")]))
        await m.composerAttachmentTask?.value
        XCTAssertEqual(batch.items.count, 100); XCTAssertNil(m.error)
        let generated = try XCTUnwrap(batch.items.last?.localFile)
        m.dismissAttachmentBatch(); XCTAssertFalse(FileManager.default.fileExists(atPath: generated.path))
    }
    func testModelImageIngestionReviewsAndDeletesOnlyGeneratedFileOnClose() async throws {
        let model = try model();let data = try bitmap()
        model.receiveComposerAttachment(.image(data,"png"));XCTAssertTrue(model.preparingComposerAttachment);XCTAssertFalse(model.canSend)
        await model.composerAttachmentTask?.value
        let file = try XCTUnwrap(model.attachmentBatch?.items.first?.localFile)
        XCTAssertEqual(try Data(contentsOf:file),data);XCTAssertFalse(model.preparingComposerAttachment);XCTAssertFalse(model.uploading)
        model.dismissAttachmentBatch();XCTAssertFalse(FileManager.default.fileExists(atPath:file.path));XCTAssertEqual(model.draft,"Synthetic image caption")
    }
    func testThreadImageRoutesToRootAndCleanupFollowsThreadClosure() async throws {
        let model = try model();model.threadRoot = try root();model.replyDraft = "Synthetic thread caption"
        model.receiveComposerAttachment(.image(try bitmap(),"png"),inThread:true)
        await model.composerAttachmentTask?.value
        XCTAssertEqual(model.attachmentBatch?.rootID,1)
        let file = try XCTUnwrap(model.attachmentBatch?.items.first?.localFile)
        model.closeThread();XCTAssertNil(model.attachmentBatch);XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }
    func testDestinationChangeAndSignOutPreventLateImageStaging() async throws {
        for signOut in [false,true] {
            let model = try model();model.receiveComposerAttachment(.image(try bitmap(),"png"))
            let task = model.composerAttachmentTask
            if signOut { model.signOutLocally() } else { model.selection = 94 }
            await task?.value
            XCTAssertNil(model.attachmentBatch);XCTAssertFalse(model.preparingComposerAttachment);XCTAssertNil(model.error)
        }
    }
    func testCaptureWithoutTheWindowAlwaysBringsTheAppBack() async throws {
        @MainActor final class Log { var steps: [String] = [] }
        let log = Log()
        func run(_ picker: @escaping @Sendable () async throws -> Data?) async throws -> Data? {
            log.steps = []
            return try await NativeScreenshotCapture.capture(hide: { log.steps.append("hide") }, show: { log.steps.append("show") }, settle: 1_000_000, using: picker)
        }
        let data = try await run { await MainActor.run { log.steps.append("pick") }; return Data([1]) }
        XCTAssertEqual(data, Data([1])); XCTAssertEqual(log.steps, ["hide", "pick", "show"])
        let cancelled = try await run { nil }
        XCTAssertNil(cancelled); XCTAssertEqual(log.steps, ["hide", "show"])
        do { _ = try await run { throw ChatAPIError.connection }; XCTFail() } catch { }
        XCTAssertEqual(log.steps, ["hide", "show"])
        let task = Task { try await run { try await Task.sleep(nanoseconds: 5_000_000_000); return nil } }
        try await Task.sleep(nanoseconds: 50_000_000); task.cancel()
        do { _ = try await task.value; XCTFail() } catch { }
        XCTAssertEqual(log.steps, ["hide", "show"])
    }
}

private actor ScreenshotCaptureTestGate {
    private var continuation:CheckedContinuation<Data?,Error>?
    private var pending:Data?
    func capture() async throws->Data? {if let pending {return pending};return try await withCheckedThrowingContinuation {continuation = $0}}
    func finish(_ data:Data) {if let continuation {self.continuation = nil;continuation.resume(returning:data)} else {pending = data}}
}
