import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeComposerIMEShortcutTests:XCTestCase {
    /// Model a focused editor without showing or activating a test window.
    private final class FocusedWindow:NSWindow { override var isKeyWindow:Bool { true } }
    private func fixture() -> (FocusedWindow,NativeComposerText.ComposerTextView) {
        _ = NSApplication.shared
        let window = FocusedWindow(contentRect:NSRect(x:-10000,y:-10000,width:400,height:100),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        let text = NativeComposerText.ComposerTextView(frame:window.contentView!.bounds)
        text.isRichText = false;text.isEditable = true;text.allowsUndo = true
        window.contentView = text;window.makeFirstResponder(text)
        return (window,text)
    }
    private func event(_ key:String,_ code:UInt16,shift:Bool = false,windowNumber:Int = 0)->NSEvent {
        NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:shift ? [.command,.shift] : .command,timestamp:0,windowNumber:windowNumber,context:nil,characters:key,charactersIgnoringModifiers:key,isARepeat:false,keyCode:code)!
    }
    func testReplacingSelectedTextWithAnotherUnicodeSpellingSupportsPasteAndUndo() throws {
        for paste in [false, true] {
            for prefix in ["", ":rocket: "] {
                let (window, editor) = fixture()
                defer { window.contentView = nil; window.close() }
                editor.displaysInlineEmoji = true
                let original = "Caf\u{e9}", revision = "Cafe\u{301}"
                editor.textStorage?.setAttributedString(editor.presentation(of: prefix + original))
                let selected = (editor.string as NSString).range(of: original)
                editor.setSelectedRange(selected)
                let history = try XCTUnwrap(editor.undoManager)
                history.groupsByEvent = false
                history.beginUndoGrouping()
                if paste {
                    let board = NSPasteboard.withUniqueName()
                    defer { board.releaseGlobally() }
                    XCTAssertTrue(board.setString(revision, forType: .string))
                    XCTAssertTrue(editor.readSelection(from: board, type: .string))
                } else {
                    editor.insertText(revision, replacementRange: selected)
                }
                history.endUndoGrouping()
                func check(_ suffix: String) {
                    XCTAssertEqual(editor.emojiProjection.map { Array($0.source.utf8) }, Array((prefix + suffix).utf8))
                }
                check(revision)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: selected.location + revision.utf16.count, length: 0))
                editor.undo(nil)
                check(original)
                editor.redo(nil)
                check(revision)
            }
        }
    }

    func testAlternateRedoRestoresDraftSelectionThroughBothKeyPaths() throws {
        let (window, text) = fixture()
        defer { window.contentView = nil; window.close() }
        let initial = "Café 👋", edited = "Café 👋 日本"
        let before = (initial as NSString).range(of: "👋")
        let after = (edited as NSString).range(of: "日本")
        text.string = initial
        text.setSelectedRange(before)
        let history = try XCTUnwrap(text.undoManager)
        history.groupsByEvent = false
        history.beginUndoGrouping()
        text.replaceWithUndo(edited, selection: after)
        history.endUndoGrouping()
        for useEquivalent in [true, false] {
            text.undo(nil)
            XCTAssertEqual(text.string, initial)
            XCTAssertEqual(text.selectedRange(), before)
            let redo = event("y", 16)
            if useEquivalent {
                XCTAssertTrue(text.performKeyEquivalent(with: redo))
            } else {
                text.keyDown(with: redo)
            }
            XCTAssertEqual(text.string, edited)
            XCTAssertEqual(text.selectedRange(), after)
            guard text.string == edited else { return }
        }
        XCTAssertFalse(text.performKeyEquivalent(with: event("Y", 16, shift: true)))
        window.makeFirstResponder(nil)
        XCTAssertFalse(text.performKeyEquivalent(with: event("y", 16)))
    }

    func testMenuHistoryRespectsMarkedTextAndCurrentDraft() throws {
        let (window, text) = fixture()
        defer { window.contentView = nil; window.close() }
        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        let history = try XCTUnwrap(text.undoManager)
        history.beginUndoGrouping()
        text.replaceWithUndo("draft")
        history.endUndoGrouping()
        text.acceptsInput = { false }
        XCTAssertFalse(text.validateUserInterfaceItem(undoItem))
        text.undo(nil)
        XCTAssertEqual(text.string, "draft")
        text.acceptsInput = { true }
        XCTAssertTrue(text.validateUserInterfaceItem(undoItem))
        text.undo(nil)
        XCTAssertTrue(text.validateUserInterfaceItem(redoItem))
        text.acceptsInput = { false }
        XCTAssertFalse(text.validateUserInterfaceItem(redoItem))
        text.acceptsInput = { true }
        text.redo(nil)
        text.setMarkedText("にほん", selectedRange: NSRange(location: 1, length: 1),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let draft = text.string, selection = text.selectedRange(), marked = text.markedRange()
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertFalse(text.validateUserInterfaceItem(undoItem))
        XCTAssertFalse(text.validateUserInterfaceItem(redoItem))
        text.undo(nil)
        text.redo(nil)
        XCTAssertEqual(text.string, draft)
        XCTAssertEqual(text.selectedRange(), selection)
        XCTAssertEqual(text.markedRange(), marked)
    }

    func testMarkedTextConsumesOnlyComposerActionEquivalentsWithoutFormatting() throws {
        let (window,text) = fixture();defer { window.contentView = nil;window.close() }
        var calls = 0;text.onFormat = { _ in calls += 1 }
        text.string = "Committed café 🟣 "
        text.setSelectedRange(NSRange(location:text.string.utf16.count,length:0))
        text.setMarkedText("にほん",selectedRange:NSRange(location:2,length:0),replacementRange:NSRange(location:NSNotFound,length:0))
        XCTAssertTrue(text.hasMarkedText())
        let value = text.string,marked = text.markedRange(),selected = text.selectedRange()
        for e in [event("b",11),event("i",34),event("c",8,shift:true),event("\r",36),event("\u{3}",76)] {
            XCTAssertTrue(text.performKeyEquivalent(with:e),"IME action must not escape to a parent Save/Send shortcut")
            XCTAssertEqual(calls,0);XCTAssertTrue(text.hasMarkedText())
            XCTAssertEqual(text.string,value);XCTAssertEqual(text.markedRange(),marked);XCTAssertEqual(text.selectedRange(),selected)
        }
        XCTAssertFalse(window.isVisible)
    }
    func testDirectKeyDownPreservesMarkedTextThenCommittedFormattingStillWorks() throws {
        let (window,text) = fixture();defer { window.contentView = nil;window.close() }
        var calls:[ChatComposerEdit.Style] = [];text.onFormat = { calls.append($0) }
        text.setMarkedText("かな",selectedRange:NSRange(location:2,length:0),replacementRange:NSRange(location:NSNotFound,length:0))
        let value = text.string,marked = text.markedRange()
        for e in [event("b",11),event("i",34),event("c",8,shift:true),event("\r",36),event("\u{3}",76)] {
            text.keyDown(with:e);XCTAssertTrue(calls.isEmpty)
            XCTAssertTrue(text.hasMarkedText());XCTAssertEqual(text.string,value);XCTAssertEqual(text.markedRange(),marked)
        }
        text.unmarkText();XCTAssertFalse(text.hasMarkedText())
        XCTAssertTrue(text.performKeyEquivalent(with:event("b",11)))
        XCTAssertTrue(text.performKeyEquivalent(with:event("i",34)))
        XCTAssertTrue(text.performKeyEquivalent(with:event("c",8,shift:true)))
        XCTAssertEqual(calls,[.bold,.italic,.codeBlock])
    }
    func testToolbarTargetUsesOnlyCommittedCurrentEditorTextAndItsSourceSelection() throws {
        let target = NativeComposerText.EditorTarget()
        let values = Values()
        values.text = ":rocket: Café "
        let composer = NativeComposerText(text: Binding(get: { values.text }, set: { values.text = $0 }),
                                          selection: Binding(get: { values.selection }, set: { values.selection = $0 }),
                                          focused: .constant(false), label: "Message", editorTarget: target)
        let coordinator = composer.makeCoordinator()
        let scroll = composer.makeComposerView(coordinator: coordinator)
        let editor = try XCTUnwrap(scroll.documentView as? NativeComposerText.ComposerTextView)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 100),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.contentView = nil; window.close() }
        window.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.setMarkedText("にほん", selectedRange: NSRange(location: 1, length: 1),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let visible = editor.string, draft = values.text, marked = editor.markedRange(), selected = editor.selectedRange()
        for style in ChatComposerEdit.Style.allCases {
            target.format(style)
            XCTAssertEqual(editor.string, visible)
            XCTAssertEqual(values.text, draft)
            XCTAssertEqual(editor.markedRange(), marked)
            XCTAssertEqual(editor.selectedRange(), selected)
        }
        editor.insertText("日本", replacementRange: marked)
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(values.text, ":rocket: Café 日本")
        editor.setSelectedRange((editor.string as NSString).range(of: "日本"))
        values.selection = NSRange(location: 0, length: 0)
        target.format(.bold)
        XCTAssertEqual(values.text, ":rocket: Café *日本*")
        // A second action before the editor has displayed the updated draft is stale.
        target.format(.italic)
        XCTAssertEqual(values.text, ":rocket: Café *日本*")
        values.text = ":rocket: Café 日本"
        window.contentView = nil
        target.format(.bold)
        XCTAssertEqual(values.text, ":rocket: Café 日本")
    }

    func testFinalizingOrClearingMarkedTextReflowsEmojiAndKeepsUndo() throws {
        let rocket = try XCTUnwrap(ChatReactionKind(rawValue: "rocket")).emoji
        for clear in [false, true] {
            let (window, editor) = fixture()
            defer { window.contentView = nil; window.close() }
            editor.displaysInlineEmoji = true
            let suffix = " :rocket: " + rocket + "\nNext :rocket:"
            let original = "`" + suffix
            let before = editor.presentation(of: original)
            editor.textStorage?.setAttributedString(before)
            let undo = try XCTUnwrap(editor.undoManager)
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
            let opening = NSRange(location: 0, length: 1)
            editor.setSelectedRange(opening)
            editor.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: opening)
            let provisional = editor.markedRange()
            XCTAssertEqual(editor.string, "かな" + String(before.string.dropFirst()))
            if clear {
                editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: provisional)
            } else {
                editor.unmarkText()
            }
            undo.endUndoGrouping()
            let prefix = clear ? "" : "かな"
            let after = prefix + suffix
            XCTAssertFalse(editor.hasMarkedText())
            XCTAssertEqual(editor.emojiProjection?.source, after)
            XCTAssertEqual(editor.string, editor.presentation(of: after).string)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: prefix.utf16.count, length: 0))
            editor.undo(nil)
            XCTAssertEqual(editor.emojiProjection?.source, original)
            XCTAssertEqual(editor.string, before.string)
            editor.redo(nil)
            XCTAssertEqual(editor.emojiProjection?.source, after)
            XCTAssertEqual(editor.string, editor.presentation(of: after).string)
        }
    }

    func testCandidateExtendingItsReplacementRangeReflowsOnlyTheRemainingSuffix() throws {
        let (window, editor) = fixture()
        defer { window.contentView = nil; window.close() }
        editor.displaysInlineEmoji = true
        editor.textStorage?.setAttributedString(editor.presentation(of: "`abcdef :rocket:"))
        editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 1))
        editor.setMarkedText("日", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 7))
        editor.insertText("日", replacementRange: editor.markedRange())
        let source = "日 :rocket:"
        XCTAssertEqual(editor.emojiProjection?.source, source)
        XCTAssertEqual(editor.string, editor.presentation(of: source).string)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
    }

    func testCandidateAndDependentEmojiUndoTogetherAcrossSeparateInputEvents() throws {
        let (window, editor) = fixture()
        defer { window.contentView = nil; window.close() }
        editor.displaysInlineEmoji = true
        let original = "A :rocket:"
        editor.textStorage?.setAttributedString(editor.presentation(of: original))
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.groupsByEvent)
        func event(_ change: () -> Void) {
            change()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.04))
            XCTAssertEqual(undo.groupingLevel, 0)
        }
        let end = NSRange(location: editor.string.utf16.count, length: 0)
        event { editor.insertText("!", replacementRange: end) }
        editor.breakUndoCoalescing()
        let opening = NSRange(location: 0, length: 1)
        editor.setSelectedRange(opening)
        event { editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: opening) }
        event { editor.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: editor.markedRange()) }
        event { editor.insertText("`", replacementRange: editor.markedRange()) }
        let committed = "` :rocket:!"
        XCTAssertEqual(editor.string, committed)
        event { editor.insertText("x", replacementRange: editor.selectedRange()) }
        editor.undo(nil)
        XCTAssertEqual(editor.string, committed)
        editor.undo(nil)
        XCTAssertEqual(editor.emojiProjection?.source, original + "!")
        XCTAssertEqual(editor.string, editor.presentation(of: original + "!").string)
        XCTAssertEqual(editor.selectedRange(), opening)
        editor.undo(nil)
        XCTAssertEqual(editor.emojiProjection?.source, original)
        editor.redo(nil)
        editor.redo(nil)
        XCTAssertEqual(editor.string, committed)
        XCTAssertEqual(editor.emojiProjection?.source, committed)
        editor.redo(nil)
        XCTAssertEqual(editor.string, "`x :rocket:!")
    }

    func testCommittedTextStillLetsSubmitShortcutReachParent() {
        let (window,text) = fixture();defer { window.contentView = nil;window.close() }
        text.string = "Committed text";XCTAssertFalse(text.hasMarkedText())
        XCTAssertFalse(text.performKeyEquivalent(with:event("\r",36)))
        XCTAssertFalse(text.performKeyEquivalent(with:event("\u{3}",76)))
    }

    private final class Values:ObservableObject {
        @Published var text = "Committed text "
        @Published var selection = NSRange(location:0,length:0)
        var saves = 0
        var cancels = 0
    }
    private struct SaveHarness:View {
        @ObservedObject var values:Values
        var body:some View {
            VStack {
                NativeComposerText(text:$values.text,selection:$values.selection,focused:.constant(false),label:"Synthetic IME editor").frame(height:100)
                Button("Synthetic Cancel") { guard NativeComposerText.allowsComposerAction else { return };values.cancels += 1 }.keyboardShortcut(.cancelAction)
                Button("Synthetic Save") { guard NativeComposerText.allowsComposerAction else { return };values.saves += 1 }.keyboardShortcut(.return,modifiers:.command)
            }.padding(16)
        }
    }
    private func editors(_ view:NSView)->[NativeComposerText.ComposerTextView] {
        (view as? NativeComposerText.ComposerTextView).map { [$0] } ?? view.subviews.flatMap(editors)
    }
    func testHostedSwiftUISaveShortcutChecksCompositionAtActualActionBoundary() async throws {
        let values = Values(),host = NSHostingView(rootView:AnyView(SaveHarness(values:Values())))
        host.rootView = AnyView(SaveHarness(values:values))
        let window = FocusedWindow(contentRect:NSRect(x:-10000,y:-10000,width:400,height:180),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = host
        defer { host.rootView = AnyView(EmptyView());window.contentView = nil;window.close() }
        for _ in 0..<12 { try await Task.sleep(nanoseconds:15_000_000);host.layoutSubtreeIfNeeded() }
        let text = try XCTUnwrap(editors(host).first)
        window.makeFirstResponder(text)
        XCTAssertTrue(window.firstResponder === text)
        text.setSelectedRange(NSRange(location:text.string.utf16.count,length:0))
        text.setMarkedText("かな",selectedRange:NSRange(location:2,length:0),replacementRange:NSRange(location:NSNotFound,length:0))
        let content = text.string,range = text.markedRange()
        XCTAssertTrue(window.performKeyEquivalent(with:event("\r",36)))
        XCTAssertEqual(values.saves,0,"A parent SwiftUI shortcut must not submit provisional text")
        XCTAssertTrue(text.hasMarkedText());XCTAssertEqual(text.string,content);XCTAssertEqual(text.markedRange(),range)
        let escape = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:0,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",isARepeat:false,keyCode:53)!
        XCTAssertTrue(window.performKeyEquivalent(with:escape))
        XCTAssertEqual(values.cancels,0,"Escape must not close the edit while composition is active")
        XCTAssertTrue(text.hasMarkedText())
        text.unmarkText()
        XCTAssertTrue(window.performKeyEquivalent(with:event("\r",36)))
        XCTAssertTrue(window.performKeyEquivalent(with:escape));XCTAssertEqual(values.cancels,1)
        XCTAssertEqual(values.saves,1,"Control: committed input still reaches the actual SwiftUI Save action")
        XCTAssertFalse(window.isVisible)
    }

}
