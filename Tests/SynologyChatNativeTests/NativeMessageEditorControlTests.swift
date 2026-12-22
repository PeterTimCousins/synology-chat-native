#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// In-process controls in an unshown window, backed only by the strict synthetic
/// timeline API. This does not establish physical interaction or menu acceptance.
@MainActor final class NativeMessageEditorControlTests:XCTestCase {
    private struct Row:View {
        @ObservedObject var model:NativeChatPreviewModel
        let id:Int64
        let owner:UUID
        let text:String
        var body:some View {
            if let post = (model.posts+model.replies).first(where:{$0.id == id}) {
                NativeMessageRow(post:post,model:model)
                    .fixtureEditor(.init(owner:owner,text:text))
            }
        }
    }
    private struct Host {
        let model:NativeChatPreviewModel
        let root:NSHostingView<AnyView>
        let window:NSWindow
        let owner:UUID
        let id:Int64
    }
    private func settle(_ host:Host, sheetMayOrderWindow: Bool = false) async throws {
        for _ in 0..<8 {
            host.root.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:10_000_000)
        }
        if sheetMayOrderWindow { XCTAssertEqual(host.window.alphaValue, 0) }
        else { XCTAssertFalse(host.window.isVisible) }
    }
    private func host(thread:Bool,text:String? = nil) async throws -> Host {
        _ = NSApplication.shared
        let model = try await NativeTimelineChecks.makeModel(actions:true)
        let id:Int64 = thread ? 1102 : 1004
        if thread { await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 1003 })) }
        let post = try XCTUnwrap((model.posts+model.replies).first { $0.id == id }),owner = UUID()
        model.beginMessageEditing(owner:owner,post:post)
        let root = NSHostingView(rootView:AnyView(Row(model:model,id:id,owner:owner,text:text ?? model.messageText(post))
            .environment(\.nativeChatStyle,ChatAppearanceStyle.dark).environment(\.colorScheme,.dark)))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:680,height:360),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = root
        addTeardownBlock { @MainActor in
            NativeTimelineChecks.releaseHeldActionSet()
            root.rootView = AnyView(EmptyView());root.layoutSubtreeIfNeeded()
            window.contentView = nil;window.close();model.signOutLocally()
        }
        let result = Host(model:model,root:root,window:window,owner:owner,id:id)
        try await settle(result)
        return result
    }
    private func editors(_ view:NSView)->[NSTextView] {
        let own = (view as? NSTextView).map { $0.isFieldEditor ? [] : [$0] } ?? []
        return own+view.subviews.flatMap(editors)
    }
    private func capture(_ host:Host,phase:String) throws {
        guard let directory = ProcessInfo.processInfo.environment["NATIVE_EDITOR_CONTROL_EVIDENCE"] else { return }
        let root = URL(fileURLWithPath:directory,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let bitmap = try XCTUnwrap(host.root.bitmapImageRepForCachingDisplay(in:host.root.bounds))
        host.root.cacheDisplay(in:host.root.bounds,to:bitmap)
        try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:root.appendingPathComponent("editor-\(host.id)-\(phase).png"),options:.withoutOverwriting)
    }
    private func saveShortcut(_ host:Host) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,
            timestamp:0,windowNumber:host.window.windowNumber,context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36))
        return host.root.performKeyEquivalent(with:event)
    }
    func testEditingAMessagePastesTextFromMixedClipboardWithoutAcceptingAFileDrop() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        let pasted = "cafe\u{301} 👩🏽‍💻\nsecond line"
        item.setString(pasted, forType: .string)
        item.setData(Data([1, 2, 3]), forType: .png)
        XCTAssertTrue(board.writeObjects([item]))
        for thread in [false, true] {
            let initial = "First SELECT last", host = try await host(thread: thread, text: initial)
            let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            let selected = (initial as NSString).range(of: "SELECT")
            editor.setSelectedRange(selected)
            XCTAssertTrue(editor.attachmentDragOperation(board).isEmpty)
            XCTAssertTrue(editor.consumeAttachment(board))
            try await settle(host)
            XCTAssertEqual(editor.string, "First " + pasted + " last")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: selected.location + pasted.utf16.count, length: 0))
            XCTAssertNil(host.model.attachmentBatch)
            XCTAssertTrue(host.model.isEditingMessage)
            editor.undo(nil)
            try await settle(host)
            XCTAssertEqual(editor.string, initial)
            editor.redo(nil)
            try await settle(host)
            XCTAssertEqual(editor.string, "First " + pasted + " last")
        }
    }

    func testReplyMenuStartsUndoAtTheOriginalMessageAndKeepsAnEmptyEditOpen() async throws {
        let model = try await NativeTimelineChecks.makeModel(actions: true)
        defer { model.signOutLocally() }
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 1003 }), around: 1102)
        let reply = try XCTUnwrap(model.replies.first { $0.id == 1102 })
        let view = NativeThreadView(appearancePreferences: NativeAppearancePreferences(defaults: nil), model: model)
            .usingNativeMessageViewport()
        let root = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 680),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer { window.contentView = nil; window.close() }
        func settleRow() async throws {
            for _ in 0..<8 { root.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        }
        func source(_ view: NSView) -> NativeMessageBodyOrigin.Marker? {
            if let marker = view as? NativeMessageBodyOrigin.Marker, marker.postID == reply.id { return marker }
            return view.subviews.lazy.compactMap(source).first
        }
        try await settleRow()
        let marker = try XCTUnwrap(source(root)), commands = try XCTUnwrap(marker.commands?())
        let menu = commands.keyboardMenu { marker.commands?() }
        let edit = menu.indexOfItem(withTitle: "Edit message")
        XCTAssertGreaterThanOrEqual(edit, 0)
        guard edit >= 0 else { return }
        let composer = try XCTUnwrap(editors(root).compactMap { $0 as? NativeComposerText.ComposerTextView }
            .first { $0.accessibilityLabel() == "Reply to thread" })
        XCTAssertTrue(window.makeFirstResponder(composer))
        let originalDraft = model.replyDraft
        menu.performActionForItem(at: edit)
        // The edit command now owns keyboard input, even before SwiftUI has
        // installed the inline editor and disabled the old reply field.
        composer.insertText("stray input", replacementRange: composer.selectedRange())
        XCTAssertEqual(model.replyDraft, originalDraft)
        XCTAssertEqual(composer.string, originalDraft)
        try await settleRow()
        let editor = try XCTUnwrap(editors(root).compactMap { $0 as? NativeComposerText.ComposerTextView }
            .first { $0.accessibilityLabel() == "Edit message" })
        XCTAssertEqual(editor.string, reply.message)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: reply.message.utf16.count, length: 0))
        XCTAssertFalse(try XCTUnwrap(editor.undoManager).canUndo)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.selectAll(nil)
        editor.delete(nil)
        try await settleRow()
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(model.isEditingMessage)
        XCTAssertTrue(editors(root).contains { $0 === editor })
        editor.undo(nil)
        try await settleRow()
        XCTAssertEqual(editor.string, reply.message)
        XCTAssertFalse(window.isVisible)
    }

    private func pressEscape(in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }

    func testSaveOnUnchangedOrBlankMessageSendsNoMutation() async throws {
        for blank in [false, true] {
            let host = try await host(thread: true, text: blank ? "  " : nil)
            host.window.alphaValue = 0
            host.window.orderBack(nil)
            try await settle(host, sheetMayOrderWindow: true)
            let editor = try XCTUnwrap(editors(host.root).first)
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            XCTAssertTrue(try saveShortcut(host))
            try await settle(host, sheetMayOrderWindow: true)
            XCTAssertEqual(host.model.isEditingMessage, blank)
            XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["mutation_attempts"] as? Int, 0)
            if blank {
                for _ in 0..<10 where host.window.attachedSheet == nil { try await settle(host, sheetMayOrderWindow: true) }
                let review = try XCTUnwrap(host.window.attachedSheet)
                try pressEscape(in: review)
                try await settle(host, sheetMayOrderWindow: true)
                XCTAssertNil(host.window.attachedSheet)
                XCTAssertEqual(editor.string, "  ")
                XCTAssertTrue(host.window.firstResponder === editor)
            }
        }
    }

    func testEscapeAfterUndoClosesTheCleanReplyEditor() async throws {
        let host = try await host(thread: true)
        let original = try XCTUnwrap(host.model.replies.first { $0.id == host.id }).message
        let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
        XCTAssertTrue(host.window.makeFirstResponder(editor))
        editor.insertText("new text", replacementRange: editor.selectedRange())
        editor.undo(nil)
        try await settle(host)
        XCTAssertTrue(editor.string.utf8.elementsEqual(original.utf8))
        try pressEscape(in: host.window)
        try await settle(host)
        XCTAssertFalse(host.model.isEditingMessage)
        XCTAssertNil(host.window.attachedSheet)
    }

    func testEscapeOnChangedTextPresentsReviewAndRetainsTheEditor() async throws {
        for thread in [false, true] {
            let host = try await host(thread: thread)
            host.window.alphaValue = 0
            let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            editor.insertText(" unsaved", replacementRange: editor.selectedRange())
            try await settle(host, sheetMayOrderWindow: true)
            let draft = editor.string
            try pressEscape(in: host.window)
            try await settle(host, sheetMayOrderWindow: true)
            XCTAssertTrue(host.model.isEditingMessage)
            XCTAssertEqual(editor.string, draft)
            let review = try XCTUnwrap(host.window.attachedSheet)
            try pressEscape(in: review)
            try await settle(host, sheetMayOrderWindow: true)
            XCTAssertNil(host.window.attachedSheet)
            XCTAssertTrue(host.window.firstResponder === editor)
            XCTAssertTrue(host.model.isEditingMessage)
            XCTAssertEqual(editor.string, draft)
        }
    }

    func testInlineMentionReplacesOnlyTheEditedTokenInMainAndThread() async throws {
        for thread in [false, true] {
            let host = try await host(thread: thread, text: "Review 👋  tomorrow")
            let editor = try XCTUnwrap(editors(host.root).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
            let mainDraft = host.model.draft, replyDrafts = host.model.threadDrafts
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: "Review 👋 ".utf16.count, length: 0))
            editor.insertText("@jrd", replacementRange: editor.selectedRange())
            try await settle(host)
            XCTAssertEqual(editor.onCompletionKey?(.accept), true)
            try await settle(host)
            XCTAssertEqual(editor.string, "Review 👋 @synthetic-jordan tomorrow")
            XCTAssertEqual(editor.emojiProjection?.source, "Review 👋 @u:20 tomorrow")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: "Review 👋 @synthetic-jordan ".utf16.count, length: 0))
            XCTAssertEqual(host.model.activeMessageEditor, host.owner)
            XCTAssertEqual(host.model.draft, mainDraft)
            XCTAssertEqual(host.model.threadDrafts, replyDrafts)
            host.model.endMessageEditing(owner: host.owner)
            XCTAssertEqual(editor.onCompletionKey?(.accept), false)
        }
    }

    func testMovingCaretWithinMentionDismissesSuggestionsUntilTypingResumes() async throws {
        for thread in [false, true] {
            let host = try await host(thread: thread, text: "Review ")
            let editor = try XCTUnwrap(editors(host.root).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            editor.insertText("@jr", replacementRange: editor.selectedRange())
            try await settle(host)
            XCTAssertEqual(editor.onCompletionKey?(.tab), true)
            let end = editor.selectedRange().location
            for (code, character, destination) in [(UInt16(123), "\u{f702}", end - 1), (124, "\u{f703}", end)] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                    timestamp: 0, windowNumber: host.window.windowNumber, context: nil, characters: character,
                    charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
                host.window.sendEvent(event)
                try await settle(host)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: destination, length: 0))
                XCTAssertEqual(editor.onCompletionKey?(.accept), false)
            }
            editor.insertText("d", replacementRange: editor.selectedRange())
            try await settle(host)
            XCTAssertEqual(editor.onCompletionKey?(.accept), true)
            try await settle(host)
            XCTAssertEqual(editor.string, "Review @synthetic-jordan ")
            XCTAssertEqual(editor.emojiProjection?.source, "Review @u:20 ")
        }
    }

    func testInlineEmojiUsesCurrentEditOwnerAndPreservesSuffix() async throws {
        let host = try await host(thread: true, text: "Review 👋  tomorrow")
        let editor = try XCTUnwrap(editors(host.root).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
        XCTAssertTrue(host.window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: "Review 👋 ".utf16.count, length: 0))
        editor.insertText(":rock", replacementRange: editor.selectedRange())
        try await settle(host)
        XCTAssertEqual(editor.onCompletionKey?(.accept), true)
        try await settle(host)
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket"))
        XCTAssertEqual(editor.string, "Review 👋 " + rocket.emoji + " tomorrow")
        editor.insertText(":smile", replacementRange: editor.selectedRange())
        try await settle(host)
        editor.insertText(":", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.string, "Review 👋 " + rocket.emoji + ChatReactionKind.smile.emoji + " tomorrow")
        let afterEmoji = editor.selectedRange()
        editor.insertText(" :rocket", replacementRange: afterEmoji)
        try await settle(host)
        XCTAssertEqual(editor.onCompletionKey?(.dismiss), true)
        editor.insertText(":", replacementRange: editor.selectedRange())
        try await settle(host)
        XCTAssertTrue(editor.string.contains(" :rocket: tomorrow"))
        XCTAssertEqual(editor.onCompletionKey?(.accept), false)
        editor.insertText("", replacementRange: NSRange(location: afterEmoji.location, length: 9))
        try await settle(host)
        editor.insertText(" :rocket", replacementRange: editor.selectedRange())
        try await settle(host)
        XCTAssertEqual(editor.onCompletionKey?(.accept), true)
        try await settle(host)
        editor.insertText(" :definitely_unknown", replacementRange: editor.selectedRange())
        try await settle(host)
        XCTAssertEqual(editor.onCompletionKey?(.dismiss), false)
        XCTAssertEqual(editor.onCompletionKey?(.accept), false)
        host.model.endMessageEditing(owner: host.owner)
        XCTAssertNil(editor.onClosingEmoji?(":rocket", NSRange(location: 7, length: 0)) ?? nil)
    }

    func testInlineEmojiButtonReplacesTheSelectionWithoutChangingEitherComposerDraft() async throws {
        func descendant<T: NSView>(_ type: T.Type, in view: NSView, label: String) -> T? {
            if let match = view as? T, match.accessibilityLabel() == label { return match }
            return view.subviews.lazy.compactMap { descendant(type, in: $0, label: label) }.first
        }
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket"))
        for thread in [false, true] {
            let original = "Café replace 👋", range = (original as NSString).range(of: "replace")
            let host = try await host(thread: thread, text: original)
            let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
            let mainDraft = host.model.draft, replyDrafts = host.model.threadDrafts
            host.window.alphaValue = 0
            host.window.orderBack(nil)
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            editor.setSelectedRange(range)
            try await settle(host, sheetMayOrderWindow: true)
            let button = try XCTUnwrap(descendant(NSButton.self, in: host.root, label: "Insert emoji"))
            XCTAssertEqual(button.frame.height, 28, accuracy: 0.5, "As tall as the buttons beside it")
            for select in [false, true] {
                button.performClick(nil)
                try await settle(host, sheetMayOrderWindow: true)
                let search = try XCTUnwrap(NSApp.windows.filter(\.isVisible).compactMap {
                    $0.contentView.flatMap { descendant(NSSearchField.self, in: $0, label: "Search emoji") }
                }.first)
                let fieldEditor = try XCTUnwrap(search.currentEditor() as? NSTextView)
                search.stringValue = "rocket"
                search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
                try await settle(host, sheetMayOrderWindow: true)
                let selector = select ? #selector(NSResponder.insertNewline(_:)) : #selector(NSResponder.cancelOperation(_:))
                XCTAssertEqual(search.delegate?.control?(search, textView: fieldEditor, doCommandBy: selector), true)
                try await settle(host, sheetMayOrderWindow: true)
                XCTAssertTrue(host.window.firstResponder === editor)
                XCTAssertEqual(editor.string, select ? "Café " + rocket.emoji + " 👋" : original)
                if !select { XCTAssertEqual(editor.selectedRange(), range) }
            }
            XCTAssertEqual(editor.emojiProjection?.source, "Café :rocket: 👋")
            XCTAssertEqual(host.model.emojiPreferences.recent.first, rocket)
            editor.undo(nil)
            XCTAssertEqual(editor.string, original)
            XCTAssertEqual(host.model.draft, mainDraft)
            XCTAssertEqual(host.model.threadDrafts, replyDrafts)
            XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["set_count"] as? Int, 0)
            host.window.orderOut(nil)
        }
    }

    func testToolbarSelectionStoresCatalogueNamesAndKeepsLiteralEmojiOnUndo() throws {
        let flag = try XCTUnwrap(ChatReactionKind(rawValue: "flag_gb"))
        let mail = try XCTUnwrap(ChatReactionKind(rawValue: "e-mail"))
        let original = flag.emoji + " 2SELECT :e-mail: `:smile:`"
        var draft = original
        var selection = NSRange(location: 0, length: 0)
        let target = NativeComposerText.EditorTarget()
        let field = NativeComposerText(text: Binding(get: { draft }, set: { draft = $0 }),
                                       selection: Binding(get: { selection }, set: { selection = $0 }),
                                       focused: .constant(false), label: "Message", editorTarget: target)
        let coordinator = field.makeCoordinator()
        let scroll = field.makeComposerView(coordinator: coordinator)
        let editor = try XCTUnwrap(scroll.documentView as? NativeComposerText.ComposerTextView)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 180),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.contentView = nil; window.close() }
        let initialDisplay = flag.emoji + " 2SELECT " + mail.emoji + " `:smile:`"
        XCTAssertEqual(editor.string, initialDisplay)
        editor.setSelectedRange((initialDisplay as NSString).range(of: "SELECT"))
        XCTAssertFalse(target.insert(flag, into: "stale draft"))
        XCTAssertTrue(target.insert(flag, into: draft))
        let updated = flag.emoji + " 2:flag_gb: :e-mail: `:smile:`"
        let display = flag.emoji + " 2" + flag.emoji + " " + mail.emoji + " `:smile:`"
        XCTAssertEqual(draft, updated)
        XCTAssertEqual(editor.string, display)
        XCTAssertEqual(NativeComposerTokens.display(updated, attributes: [:]).string, display)
        editor.undo(nil)
        XCTAssertEqual(draft, original)
        editor.redo(nil)
        XCTAssertEqual(draft, updated)
        window.contentView = nil
        XCTAssertFalse(target.insert(mail, into: draft))
    }

    func testEditingBeforeEmojiReflowsOnlyItsDisplayAndUndoesInOneStep() async throws {
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket"))
        let original = "First :rocket:\r\nNext :rocket:"
        let host = try await host(thread: true, text: original)
        let editor = try XCTUnwrap(editors(host.root).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
        XCTAssertTrue(host.window.makeFirstResponder(editor))
        let undo = try XCTUnwrap(editor.undoManager)
        undo.groupsByEvent = false
        while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        let ordinary = "First " + rocket.emoji + "\r\nNext " + rocket.emoji
        let inside = "`First :rocket:\r\nNext " + rocket.emoji
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        undo.beginUndoGrouping()
        editor.insertText("`", replacementRange: editor.selectedRange())
        try await settle(host)
        undo.endUndoGrouping()
        XCTAssertEqual(editor.string, inside)
        XCTAssertEqual(editor.emojiProjection?.source, "`" + original)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
        undo.undo(); try await settle(host)
        XCTAssertEqual(editor.string, ordinary)
        XCTAssertEqual(editor.emojiProjection?.source, original)
        undo.redo(); try await settle(host)
        XCTAssertEqual(editor.string, inside)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        undo.beginUndoGrouping()
        editor.deleteBackward(nil)
        try await settle(host)
        undo.endUndoGrouping()
        XCTAssertEqual(editor.string, ordinary)
        XCTAssertEqual(editor.emojiProjection?.source, original)
        undo.undo(); try await settle(host)
        XCTAssertEqual(editor.string, inside)
        XCTAssertEqual(editor.emojiProjection?.source, "`" + original)
    }

    func testCommittingMarkedTextReflowsFollowingEmojiInMessageAndReply() async throws {
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket")).emoji
        for thread in [false, true] {
            let prefix = thread ? "`" : "A"
            let replacement = thread ? "日本" : "`"
            let suffix = " :rocket: " + rocket + "\r\nNext :rocket:"
            let host = try await host(thread: thread, text: prefix + suffix)
            let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: 0, length: prefix.utf16.count))
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
            editor.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: editor.markedRange())
            try await settle(host)
            XCTAssertTrue(editor.hasMarkedText())
            editor.insertText(replacement, replacementRange: editor.markedRange())
            try await settle(host)
            let expected = replacement + suffix
            XCTAssertFalse(editor.hasMarkedText())
            XCTAssertEqual(editor.emojiProjection?.source, expected)
            XCTAssertEqual(editor.string, NativeComposerTokens.display(expected, attributes: [:]).string)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: replacement.utf16.count, length: 0))
            XCTAssertTrue(try saveShortcut(host))
            try await settle(host)
            let saved = (thread ? host.model.replies : host.model.posts).first { $0.id == host.id }
            XCTAssertEqual(saved?.message, expected)
        }
    }

    func testPickerInCodeInsertsLiteralNameAndCanUndoWithoutChangingAdjacentEmoji() throws {
        let kind = try XCTUnwrap(ChatReactionKind(rawValue: "rocket"))
        for (initial, expected) in [("Outside :rocket: `HERE`", "Outside " + kind.emoji + " `:rocket:`"),
                                    ("```\r\nHERE\r\n```", "```\r\n:rocket:\r\n```")] {
            var draft = initial, selected = NSRange(location: 0, length: 0)
            let target = NativeComposerText.EditorTarget()
            let field = NativeComposerText(text: Binding(get: { draft }, set: { draft = $0 }),
                                           selection: Binding(get: { selected }, set: { selected = $0 }),
                                           focused: .constant(false), label: "Message", editorTarget: target)
            let coordinator = field.makeCoordinator()
            let scroll = field.makeComposerView(coordinator: coordinator)
            let editor = try XCTUnwrap(scroll.documentView as? NativeComposerText.ComposerTextView)
            let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 480, height: 180),
                                  styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = scroll
            defer { window.contentView = nil; window.close() }
            let oldDisplay = editor.string
            editor.setSelectedRange((oldDisplay as NSString).range(of: "HERE"))
            XCTAssertTrue(target.insert(kind, into: draft))
            XCTAssertEqual(editor.string, expected)
            XCTAssertEqual(draft, initial.replacingOccurrences(of: "HERE", with: ":rocket:"))
            XCTAssertEqual(NativeComposerTokens.display(draft, attributes: [:]).string, editor.string)
            editor.undo(nil)
            XCTAssertEqual(editor.string, oldDisplay)
            XCTAssertEqual(draft, initial)
            editor.redo(nil)
            XCTAssertEqual(editor.string, expected)
        }
    }

    func testPastingMessageTextNormalizesOnlyClipboardCharactersAndRestoresSelectionOnUndo() async throws {
        let original = "Prior\u{00a0}:rocket: LEFT\r\nKeep"
        let pasted = "A\u{00a0}B\r\nC\rD\u{202f}👋"
        let normalized = "A B\nCD\u{202f}👋"
        let host = try await host(thread: true, text: original)
        let editor = try XCTUnwrap(editors(host.root).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
        XCTAssertTrue(host.window.makeFirstResponder(editor))
        let replaced = (editor.string as NSString).range(of: "LEFT")
        editor.setSelectedRange(replaced)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString(pasted, forType: .string))
        XCTAssertTrue(editor.readSelection(from: board))
        let expected = original.replacingOccurrences(of: "LEFT", with: normalized)
        XCTAssertEqual(editor.emojiProjection?.source, expected)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: replaced.location + normalized.utf16.count, length: 0))
        editor.undo(nil)
        XCTAssertEqual(editor.emojiProjection?.source, original)
        XCTAssertEqual(editor.selectedRange(), replaced)
        editor.redo(nil)
        XCTAssertEqual(editor.emojiProjection?.source, expected)
    }

    func testPasteCompletesShortcodesAcrossSelectionBoundariesAndKeepsCodeLiteral() async throws {
        let original = "Before :rocREPLACEet: `CODE`"
        let host = try await host(thread: false, text: original)
        let editor = try XCTUnwrap(editors(host.root).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
        XCTAssertTrue(host.window.makeFirstResponder(editor))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func paste(_ text: String, over needle: String) {
            editor.setSelectedRange((editor.string as NSString).range(of: needle))
            board.clearContents()
            XCTAssertTrue(board.setString(text, forType: .string))
            XCTAssertTrue(editor.readSelection(from: board))
        }
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket")).emoji
        paste("k", over: "REPLACE")
        XCTAssertEqual(editor.string, "Before " + rocket + " `CODE`")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: "Before ".utf16.count + rocket.utf16.count, length: 0))
        XCTAssertEqual(editor.emojiProjection?.source, "Before :rocket: `CODE`")
        paste(":rocket: " + rocket, over: "CODE")
        XCTAssertEqual(editor.string, "Before " + rocket + " `:rocket: " + rocket + "`")
        XCTAssertEqual(editor.emojiProjection?.source, "Before :rocket: `:rocket: " + rocket + "`")
    }

    func testExistingShortcodeAndIdenticalPastedEmojiKeepDistinctSourcesAcrossSave() async throws {
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket"))
        let original = "A " + rocket.emoji + " :rocket::rocket: and `:rocket:`"
        let host = try await host(thread: false, text: original)
        let editor = try XCTUnwrap(editors(host.root).compactMap { $0 as? NativeComposerText.ComposerTextView }.first)
        XCTAssertTrue(host.window.makeFirstResponder(editor))
        let displayPrefix = "A " + rocket.emoji + " "
        XCTAssertEqual(editor.string, displayPrefix + rocket.emoji + rocket.emoji + " and `:rocket:`")
        XCTAssertEqual(editor.emojiProjection?.source, original)
        let between = NSRange(location: (displayPrefix + rocket.emoji).utf16.count, length: 0)
        let modelCursor = NSRange(location: (displayPrefix + ":rocket:").utf16.count, length: 0)
        XCTAssertEqual(editor.emojiProjection?.sourceRange(between), modelCursor)
        XCTAssertEqual(editor.emojiProjection?.displayRange(modelCursor), between)
        editor.setSelectedRange(between)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString(rocket.emoji, forType: .string)
        XCTAssertTrue(editor.readSelection(from: pasteboard, type: .string))
        try await settle(host)
        let expected = displayPrefix + ":rocket:" + rocket.emoji + ":rocket: and `:rocket:`"
        XCTAssertEqual(editor.emojiProjection?.source, expected)
        XCTAssertTrue(try saveShortcut(host))
        try await settle(host)
        XCTAssertEqual(host.model.posts.first(where: { $0.id == host.id })?.message, expected)
    }

    func testPastingPartOfAHandleResolvesTheEditedRunAndRestoresSelectionOnUndo() async throws {
        for thread in [false, true] {
            let original = "@synthetic-alex\n@synthetic-alex :rocket: @synthetic-alex @synXjordan tomorrow"
            let host = try await host(thread: thread, text: original)
            let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
            let visible = (editor.string as NSString).range(of: "X")
            editor.setSelectedRange(visible)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("thetic-", forType: .string)
            XCTAssertTrue(editor.readSelection(from: board, type: .string))
            try await settle(host)
            let expected = "@synthetic-alex\n@synthetic-alex :rocket: @u:10 @u:20 tomorrow"
            XCTAssertEqual(editor.emojiProjection?.source, expected)
            XCTAssertEqual(editor.selectedRange().location, (editor.string as NSString).range(of: " tomorrow").location)
            editor.undo(nil)
            try await settle(host)
            XCTAssertEqual(editor.emojiProjection?.source, original)
            XCTAssertEqual(editor.selectedRange(), visible)
            editor.redo(nil)
            try await settle(host)
            XCTAssertTrue(try saveShortcut(host))
            try await settle(host)
            XCTAssertEqual((thread ? host.model.replies : host.model.posts).first { $0.id == host.id }?.message, expected)
        }
    }

    func testPastedMentionLeavesCodeAndLinksLiteralAndKeepsUnrelatedNamesOnOtherLines() async throws {
        let host = try await host(thread: false, text: "@synthetic-alex\nHERE")
        let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
        let pasted = "« @SYNTHETIC-JORDAN »\r\nCODE @synthetic-alex CODE [ @synthetic-alex ] <https://example.test|Ask [ @synthetic-alex now> @SYNTHETIC-JORDAN"
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(pasted.replacingOccurrences(of: "CODE", with: "\u{60}"), forType: .string)
        editor.setSelectedRange((editor.string as NSString).range(of: "HERE"))
        XCTAssertTrue(editor.readSelection(from: board, type: .string))
        try await settle(host)
        XCTAssertEqual(editor.emojiProjection?.source, "@synthetic-alex\n« @u:20 »\n\u{60} @synthetic-alex \u{60} [ @synthetic-alex ] <https://example.test|Ask [ @synthetic-alex now> @u:20")
    }

    func testEditingInsideMentionTurnsItIntoTextAndUndoRestoresItsIdentity() async throws {
        let original = "Review @u:20 tomorrow :rocket:"
        for thread in [false, true] {
            let host = try await host(thread: thread, text: original)
            let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
            let name = "@" + (try XCTUnwrap(host.model.mentionNames[20]))
            let visible = (editor.string as NSString).range(of: name)
            XCTAssertNotEqual(visible.location, NSNotFound)
            guard visible.location != NSNotFound else { return }
            let range = NSRange(location: visible.location + 1, length: 2)
            editor.setSelectedRange(range)
            try await settle(host)
            XCTAssertEqual(editor.selectedRange(), range)
            if thread {
                editor.insertText("XY", replacementRange: range)
            } else {
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                board.setString("XY", forType: .string)
                XCTAssertTrue(editor.readSelection(from: board, type: .string))
            }
            try await settle(host)
            XCTAssertEqual(editor.emojiProjection?.source, original.replacingOccurrences(of: "@u:20", with: "@XY" + name.dropFirst(3)))
            XCTAssertNil(editor.textStorage?.attribute(.backgroundColor, at: range.location, effectiveRange: nil))
            XCTAssertNil(editor.textStorage?.attribute(.backgroundColor, at: range.location + 3, effectiveRange: nil))
            editor.undo(nil)
            try await settle(host)
            XCTAssertTrue(editor.string.contains(name))
            XCTAssertEqual(editor.emojiProjection?.source, original)
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            editor.insertText("Please ", replacementRange: editor.selectedRange())
            try await settle(host)
            XCTAssertTrue(try saveShortcut(host))
            try await settle(host)
            XCTAssertEqual(host.model.posts.first(where: { $0.id == host.id })?.message ??
                           host.model.replies.first(where: { $0.id == host.id })?.message, "Please " + original)
        }
    }

    func testTypingInMiddleOfAnExactUsernamePreservesSpellingCaretAndUndo() async throws {
        for thread in [false, true] {
            let original = "Talk to @SYNTHETIC-JORXAN tomorrow"
            let host = try await host(thread: thread, text: original)
            let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
            let x = (original as NSString).range(of: "X")
            editor.setSelectedRange(x)
            editor.insertText("d", replacementRange: x)
            try await settle(host)
            let label = original.replacingOccurrences(of: "X", with: "d")
            XCTAssertEqual(editor.string, label)
            XCTAssertEqual(editor.emojiProjection?.source, "Talk to @u:20 tomorrow")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: NSMaxRange(x), length: 0))
            editor.undo(nil)
            try await settle(host)
            XCTAssertEqual(editor.emojiProjection?.source, original)
            editor.redo(nil)
            try await settle(host)
            XCTAssertEqual(editor.string, label)
            XCTAssertEqual(editor.emojiProjection?.source, "Talk to @u:20 tomorrow")
            XCTAssertTrue(try saveShortcut(host))
            try await settle(host)
            XCTAssertEqual((thread ? host.model.replies : host.model.posts).first { $0.id == host.id }?.message, "Talk to @u:20 tomorrow")
        }
    }

    func testTypedMentionWaitsForInputMethodCommit() async throws {
        let host = try await host(thread: false, text: "Ask @synthetic-jorda")
        let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
        let end = NSRange(location: editor.string.utf16.count, length: 0)
        editor.setSelectedRange(end)
        editor.setMarkedText("N", selectedRange: NSRange(location: 1, length: 0), replacementRange: end)
        try await settle(host)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.emojiProjection?.source, "Ask @synthetic-jordaN")
        editor.insertText("N", replacementRange: editor.markedRange())
        try await settle(host)
        XCTAssertEqual(editor.string, "Ask @synthetic-jordaN")
        XCTAssertEqual(editor.emojiProjection?.source, "Ask @u:20")
        editor.undo(nil)
        try await settle(host)
        XCTAssertEqual(editor.emojiProjection?.source, "Ask @synthetic-jorda")
    }

    func testTypingLongerAccountIDKeepsDigitsAndExtendingANameMakesItLiteral() async throws {
        let host = try await host(thread: false, text: "Review ")
        let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        for part in ["@u:", "2", "0", "1", " ", "@u:20", " "] {
            editor.insertText(part, replacementRange: editor.selectedRange())
            try await settle(host)
        }
        let username = try XCTUnwrap(host.model.mentionNames[20])
        let visible = "Review @u:201 @" + username
        XCTAssertEqual(editor.string, visible + " ")
        XCTAssertEqual(editor.emojiProjection?.source, "Review @u:201 @u:20 ")
        editor.setSelectedRange(NSRange(location: visible.utf16.count, length: 0))
        editor.insertText("X", replacementRange: editor.selectedRange())
        try await settle(host)
        XCTAssertEqual(editor.emojiProjection?.source, visible + "X ")
        editor.undo(nil)
        try await settle(host)
        XCTAssertEqual(editor.emojiProjection?.source, "Review @u:201 @u:20 ")
    }

    func testCommittingInputBeforeMentionRechecksCodeAndUndoRestoresTheName() async throws {
        let original = "Ask @u:20 tomorrow"
        let host = try await host(thread: true, text: original)
        let editor = try XCTUnwrap(editors(host.root).first as? NativeComposerText.ComposerTextView)
        let name = try XCTUnwrap(host.model.mentionNames[20])
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        try await settle(host)
        XCTAssertTrue(editor.hasMarkedText())
        editor.insertText("`", replacementRange: editor.markedRange())
        try await settle(host)
        XCTAssertEqual(editor.string, "`" + original)
        XCTAssertEqual(editor.emojiProjection?.source, "`" + original)
        editor.undo(nil)
        try await settle(host)
        XCTAssertEqual(editor.string, "Ask @" + name + " tomorrow")
        XCTAssertEqual(editor.emojiProjection?.source, original)
        editor.redo(nil)
        try await settle(host)
        XCTAssertEqual(editor.string, "`" + original)
    }

    func testActualSaveControlLocksPendingEditorAndCommitsOnceInMainAndThread() async throws {
        for thread in [false,true] {
            let text = "Synthetic row edit cafe\u{301} 😀\nExact second line.",host = try await host(thread:thread,text:"Initial editor draft")
            let editor = try XCTUnwrap(editors(host.root).first)
            XCTAssertTrue(host.window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location:0,length:(editor.string as NSString).length))
            editor.insertText(text,replacementRange:editor.selectedRange())
            try await settle(host)
            XCTAssertEqual(editor.string,text)
            try capture(host,phase:"before-save")
            let draft = host.model.draft,threadDrafts = host.model.threadDrafts
            NativeTimelineChecks.holdNextActionSet()
            XCTAssertTrue(try saveShortcut(host))
            for _ in 0..<100 {
                if NativeTimelineChecks.safeActionSnapshot()["holding_set"] as? Bool == true { break }
                try await Task.sleep(nanoseconds:5_000_000)
            }
            XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["holding_set"] as? Bool,true)
            try await settle(host)
            XCTAssertEqual(host.model.activeMessageEditor,host.owner)
            XCTAssertTrue(host.model.pendingMessageActions.contains(host.id))
            XCTAssertTrue(try XCTUnwrap(editors(host.root).first) === editor)
            XCTAssertFalse(editor.isEditable)
            let native = try XCTUnwrap(editor as? NativeComposerText.ComposerTextView)
            let selection = editor.selectedRange()
            native.undo(nil)
            XCTAssertEqual(editor.string, text)
            XCTAssertEqual(editor.selectedRange(), selection)
            native.redo(nil)
            XCTAssertEqual(editor.string, text)
            let event = try XCTUnwrap(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
                windowNumber:host.window.windowNumber,context:nil,characters:"x",charactersIgnoringModifiers:"x",isARepeat:false,keyCode:7))
            host.window.sendEvent(event)
            try await settle(host)
            XCTAssertEqual(editor.string,text)
            _ = try saveShortcut(host)
            try await settle(host)
            XCTAssertEqual(host.model.activeMessageEditor,host.owner)
            try capture(host,phase:"pending-save")
            XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["set_count"] as? Int,0)
            NativeTimelineChecks.releaseHeldActionSet()
            for _ in 0..<100 where host.model.isEditingMessage { try await Task.sleep(nanoseconds:5_000_000) }
            try await settle(host)
            XCTAssertFalse(host.model.isEditingMessage);XCTAssertTrue(host.model.pendingMessageActions.isEmpty)
            XCTAssertEqual(NativeTimelineChecks.safeActionSnapshot()["set_count"] as? Int,1)
            let canonical = try XCTUnwrap((host.model.posts+host.model.replies).first { $0.id == host.id })
            XCTAssertTrue(canonical.message.utf8.elementsEqual(text.utf8))
            XCTAssertEqual(host.model.draft,draft);XCTAssertEqual(host.model.threadDrafts,threadDrafts)
        }
    }
}
#endif
