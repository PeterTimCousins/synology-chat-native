import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

final class ChatSearchCompletionTests: XCTestCase {
    private let users = [ChatSearchEntity(id:10,label:"Peter Coulson",aliases:["Peter Coulson"])]
    func testCapturedFilterCannotReplaceTextAfterCanonicalReorderingElsewhere() throws {
        let original = "has:f x\u{301}\u{323}"
        let reordered = "has:f x\u{323}\u{301}"
        XCTAssertEqual(original, reordered)
        let caret = NSRange(location: 5, length: 0)
        let token = try XCTUnwrap(ChatSearchCompletion.trigger(text: original, selection: caret))
        let suggestion = try XCTUnwrap(ChatSearchQuery.suggestions(token: token.prefix, users: [], channels: []).first)
        XCTAssertNil(ChatSearchCompletion.applying(suggestion, trigger: token, text: reordered, selection: caret))
    }

    @MainActor func testCompletingRepeatedFilterUsesCurrentFieldEditorUnicodeOffsets() async throws {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
        let host = NSHostingView(rootView: NativeMessageSearchView(model: model))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 740, height: 580),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        func searchField(_ view: NSView) -> NSSearchField? {
            (view as? NSSearchField) ?? view.subviews.lazy.compactMap(searchField).first
        }
        try await settle()
        let field = try XCTUnwrap(searchField(host))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let coordinator = try XCTUnwrap(field.delegate as? NativeSearchTextField.Coordinator)
        let suffix = " has:f has:f"
        editor.insertText("Café" + suffix, replacementRange: editor.selectedRange())
        try await settle()
        let prefix = "Cafe\u{301}"
        editor.insertText(prefix, replacementRange: NSRange(location: 0, length: 4))
        let caret = NSRange(location: (prefix + " has:f").utf16.count, length: 0)
        editor.setSelectedRange(caret)
        try await settle()
        XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        try await settle()
        XCTAssertTrue(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await settle()
        XCTAssertEqual(Array(editor.string.utf8), Array((prefix + " has:file has:f").utf8))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: (prefix + " has:file ").utf16.count, length: 0))
    }
    func testClosingCalendarRestoresOnlyTheOriginalCaretOrAppKitsSelectAll() throws {
        let source = "Café 🐈 before:2018-11-10 report"
        let caret = NSRange(location: "Café 🐈 before:2018-11-10".utf16.count, length: 0)
        let all = NSRange(location: 0, length: source.utf16.count)
        let trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text: source, selection: caret))
        XCTAssertEqual(trigger.caretAfterCalendarDismissal(text: source, current: all), caret)
        XCTAssertEqual(trigger.caretAfterCalendarDismissal(text: source, current: caret), caret)
        XCTAssertNil(trigger.caretAfterCalendarDismissal(text: source, current: NSRange(location: 1, length: 0)))
        XCTAssertNil(trigger.caretAfterCalendarDismissal(text: source + "x", current: caret))
        XCTAssertNil(trigger.caretAfterCalendarDismissal(text: source.decomposedStringWithCanonicalMapping, current: caret))
    }

    func testCaretTokenReplacementPreservesUnicodePrefixAndTrailingFilters() throws {
        let text = "😀 Native has:fi before:2026-10-31",range = (text as NSString).range(of:"has:fi")
        let caret = NSRange(location:range.location+5,length:0),trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text:text,selection:caret))
        XCTAssertEqual(trigger.prefix,"has:f");XCTAssertEqual(trigger.range,range)
        let choice = try XCTUnwrap(ChatSearchQuery.suggestions(token:trigger.prefix,users:[],channels:[]).first)
        let result = try XCTUnwrap(ChatSearchCompletion.applying(choice,trigger:trigger,text:text,selection:caret))
        XCTAssertEqual(result.text,"😀 Native has:file before:2026-10-31")
        XCTAssertEqual(result.selection.location,"😀 Native has:file ".utf16.count)
    }
    func testCaretSelectsEarlierOperatorInsteadOfFinalQueryToken() throws {
        let text = "from:Pe has:file",caret = NSRange(location:7,length:0)
        let trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text:text,selection:caret))
        XCTAssertEqual(trigger.prefix,"from:Pe")
        let choice = try XCTUnwrap(ChatSearchQuery.suggestions(token:trigger.prefix,users:users,channels:[]).first)
        let result = try XCTUnwrap(ChatSearchCompletion.applying(choice,trigger:trigger,text:text,selection:caret))
        XCTAssertEqual(result.text,"from:\"Peter Coulson\" has:file")
    }
    func testSelectionsSplitGraphemesAndQuotedLiteralsDoNotComplete() {
        for (text,range) in [("has:fi",NSRange(location:0,length:6)),("😀 has:fi",NSRange(location:1,length:0)),("e\u{301} has:fi",NSRange(location:1,length:0)),("\"has:fi\"",NSRange(location:8,length:0))] {
            XCTAssertNil(ChatSearchCompletion.trigger(text:text,selection:range))
        }
    }
    func testStaleSelectionSourceAndTrailingTextCannotApplyCapturedChoice() throws {
        let text = "has:fi words",caret = NSRange(location:6,length:0)
        let trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text:text,selection:caret)),choice = try XCTUnwrap(ChatSearchQuery.suggestions(token:trigger.prefix,users:[],channels:[]).first)
        XCTAssertNil(ChatSearchCompletion.applying(choice,trigger:trigger,text:text,selection:NSRange(location:5,length:0)))
        XCTAssertNil(ChatSearchCompletion.applying(choice,trigger:trigger,text:"has:fi other",selection:caret))
        XCTAssertNil(ChatSearchCompletion.applying(choice,trigger:trigger,text:"has:fi",selection:caret))
    }
    func testModifierCompletionLeavesCaretAfterColonForValueEntry() throws {
        let text = "fil rest",caret = NSRange(location:3,length:0),trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text:text,selection:caret))
        let choice = try XCTUnwrap(ChatSearchQuery.suggestions(token:trigger.prefix,users:[],channels:[]).first)
        let result = try XCTUnwrap(ChatSearchCompletion.applying(choice,trigger:trigger,text:text,selection:caret))
        XCTAssertEqual(result.text,"filetype: rest");XCTAssertEqual(result.selection.location,9)
        XCTAssertEqual(ChatComposerEdit.insert("pdf",into:result.text,selection:result.selection).text,"filetype:pdf rest")
    }
    func testQuotedSpacedNameCompletionReplacesCompleteQuotedTokenAtCaret() throws {
        let text = "from:\"Peter C\" has:file",caret = NSRange(location:13,length:0)
        let trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text:text,selection:caret))
        let matches = ChatSearchQuery.suggestions(token:trigger.prefix,users:users,channels:[])
        XCTAssertEqual(matches.count,1)
        let result = try XCTUnwrap(ChatSearchCompletion.applying(matches[0],trigger:trigger,text:text,selection:caret))
        XCTAssertEqual(result.text,"from:\"Peter Coulson\" has:file")
    }
    func testGeneralEntityCompletionReplacesMiddleWordAndPreservesOtherFilters() throws {
        let text = "has:file Peter before:2026-10-31",caret = NSRange(location:14,length:0)
        let trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text:text,selection:caret))
        XCTAssertEqual(trigger.prefix,"Peter")
        let choice = try XCTUnwrap(ChatSearchQuery.suggestions(token:trigger.prefix,users:users,channels:[]).first)
        let changed = try XCTUnwrap(ChatSearchCompletion.applying(choice,trigger:trigger,text:text,selection:caret))
        XCTAssertEqual(changed.text,"has:file from:\"Peter Coulson\" before:2026-10-31")
        XCTAssertEqual(changed.selection.location,"has:file from:\"Peter Coulson\" ".utf16.count)
    }
    func testDateTriggersUseDedicatedChooserAndUnknownURLsDoNotSuggestModifiers() throws {
        for value in ["before:","after:"] {
            let trigger = try XCTUnwrap(ChatSearchCompletion.trigger(text:value,selection:NSRange(location:value.utf16.count,length:0)))
            XCTAssertEqual(trigger.prefix,value);XCTAssertTrue(ChatSearchQuery.suggestions(token:value,users:[],channels:[]).isEmpty)
        }
        XCTAssertTrue(ChatSearchQuery.suggestions(token:"https://example.test/has:fi",users:[],channels:[]).isEmpty)
    }

    func testReopeningDateOperatorReadsItsOwnDayAtTheCaret() throws {
        let query = "Café 🐈 after:2024/2/29 before:2026-10-25 after:2026-02-30 before:"
        let calendar = ChatSearchFilters.localCalendar
        func day(_ leading: String) throws -> DateComponents? {
            let caret = NSRange(location: leading.utf16.count, length: 0)
            let token = try XCTUnwrap(ChatSearchCompletion.trigger(text: query, selection: caret))
            XCTAssertNotNil(token.dateOperator)
            return token.existingFilterDate.map { calendar.dateComponents([.year, .month, .day], from: $0) }
        }
        XCTAssertEqual(try day("Café 🐈 after:"), DateComponents(year: 2024, month: 2, day: 29))
        XCTAssertEqual(try day("Café 🐈 after:2024/2"), DateComponents(year: 2024, month: 2, day: 29))
        XCTAssertEqual(try day("Café 🐈 after:2024/2/29"), DateComponents(year: 2024, month: 2, day: 29))
        XCTAssertEqual(try day("Café 🐈 after:2024/2/29 before:"), DateComponents(year: 2026, month: 10, day: 25))
        XCTAssertNil(try day("Café 🐈 after:2024/2/29 before:2026-10-25 after:"))
        XCTAssertNil(try day(query))
    }
}

@MainActor final class NativeSearchFieldKeyTests:XCTestCase {
    func testCalendarCommitsTheHighlightedDayWithReturnKeypadEnterOrTab() throws {
        let picker = NativeSearchDayPicker.Picker()
        picker.datePickerStyle = .clockAndCalendar
        picker.datePickerElements = .yearMonthDay
        let day = try ChatSearchQuery.date("2024-02-29", calendar: ChatSearchFilters.localCalendar)
        picker.dateValue = day
        var accepted: [Date] = []
        var cancellations = 0
        picker.choose = { accepted.append($0) }
        picker.cancel = { cancellations += 1 }
        for (code, characters) in [(36, "\r"), (76, "\r"), (48, "\t"), (53, "\u{1b}")] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: code == 76 ? .numericPad : [], timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)))
            picker.keyDown(with: event)
        }
        XCTAssertEqual(accepted, [day, day, day])
        XCTAssertEqual(cancellations, 1)
        picker.selectedDay(nil)
        XCTAssertEqual(accepted, [day, day, day, day])
        NativeSearchDayPicker.dismantleNSView(picker, coordinator: ())
        picker.selectedDay(nil)
        XCTAssertEqual(accepted.count, 4)
    }

    func testCalendarRangeUsesLocalDaysAndOneHundredCalendarYears() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo"))
        let today = try ChatSearchQuery.date("2018-11-04", calendar: calendar)
        let range = NativeSearchCalendar.dateRange(today: today, calendar: calendar)
        XCTAssertEqual(range.lowerBound, try ChatSearchQuery.date("1970-01-01", calendar: calendar))
        XCTAssertEqual(range.upperBound, try ChatSearchQuery.date("2118-11-04", calendar: calendar))
    }

    func testRestoringFocusAfterCompletionPreservesTheMiddleInsertionPoint() async throws {
        let prefix = "Café 🐈 before:2026-10-25 "
        let query = prefix + "has:file"
        var selection = NSRange(location: prefix.utf16.count, length: 0)
        let search = NativeSearchTextField(text: .constant(query),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            focused: .constant(true), placeholder: "Search") { _ in false }
        let coordinator = search.makeCoordinator()
        let field = NSSearchField(string: query)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 32),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = field
        defer { window.close() }
        coordinator.field = field
        field.delegate = coordinator
        coordinator.requestFocus()
        // AppKit can return focus itself as the popover closes.
        XCTAssertTrue(window.makeFirstResponder(field))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: prefix.utf16.count, length: 0))
        XCTAssertEqual(selection, editor.selectedRange())
        editor.insertText("report ", replacementRange: editor.selectedRange())
        XCTAssertEqual(editor.string, prefix + "report has:file")
    }

    func testFocusedSearchEditorLeavesRoomForSearchAndClearButtons() throws {
        let search = NativeSearchTextField(text: .constant("Survey"), selection: .constant(NSRange(location: 6, length: 0)),
                                           focused: .constant(false), placeholder: "Filter tagged messages") { _ in false }
        let host = NSHostingView(rootView: search.frame(width: 320, height: 30))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 30),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func findField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { findField(in: $0) }.first
        }
        let field = try XCTUnwrap(findField(in: host))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
        let visibleText = editor.convert(editor.visibleRect, to: field)
        let searchButton = cell.searchButtonRect(forBounds: field.bounds)
        let clearButton = cell.cancelButtonRect(forBounds: field.bounds)
        XCTAssertGreaterThan(visibleText.width, 100)
        XCTAssertFalse(searchButton.isEmpty)
        XCTAssertFalse(clearButton.isEmpty)
        // macOS 27 starts the text just inside the padded icon rect. Accept the system's own text origin.
        let stock = NSSearchField(frame: field.bounds)
        let systemText = try XCTUnwrap(stock.cell as? NSSearchFieldCell).searchTextRect(forBounds: field.bounds)
        XCTAssertGreaterThanOrEqual(visibleText.minX, min(searchButton.maxX - 1, systemText.minX))
        XCTAssertLessThanOrEqual(visibleText.maxX, clearButton.minX + 1)
    }

    func testDelegateRoutesCompletionKeysAndLeavesUnrelatedMovementToFieldEditor() {
        var text = "has:fi",selection = NSRange(location:6,length:0),focused = true,keys:[NativeSearchFieldCommand] = []
        let field = NativeSearchTextField(text:Binding(get:{text},set:{text=$0}),selection:Binding(get:{selection},set:{selection=$0}),focused:Binding(get:{focused},set:{focused=$0}),placeholder:"Search") { keys.append($0);return true }
        let coordinator = field.makeCoordinator(),editor = NSTextView(),control = NSSearchField()
        for selector in [#selector(NSResponder.moveDown(_:)),#selector(NSResponder.moveUp(_:)),#selector(NSResponder.insertTab(_:)),#selector(NSResponder.insertBacktab(_:)),#selector(NSResponder.pageUp(_:)),#selector(NSResponder.pageDown(_:)),#selector(NSResponder.scrollPageDown(_:)),#selector(NSResponder.scrollPageUp(_:)),#selector(NSResponder.insertNewline(_:)),#selector(NSResponder.cancelOperation(_:))] {
            XCTAssertTrue(coordinator.control(control,textView:editor,doCommandBy:selector))
        }
        XCTAssertEqual(keys,[.next,.previous,.tab,.backtab,.previousPage,.nextPage,.nextPage,.previousPage,.submit,.cancel]);XCTAssertFalse(coordinator.control(control,textView:editor,doCommandBy:#selector(NSResponder.moveLeft(_:))))
    }
    func testSearchPagingStartsUnselectedAndSkipsOverflowAcrossGroups() {
        let first: [Int?] = (0..<100).map { $0 }
        let rows = first + [nil, 100, 101, 102]
        XCTAssertEqual(ChatSuggestionNavigation.selection(in: rows, from: nil, moving: 10), 9)
        XCTAssertEqual(ChatSuggestionNavigation.selection(in: rows, from: nil, moving: -10), 0)
        XCTAssertEqual(ChatSuggestionNavigation.selection(in: rows, from: 90, moving: 10), 100)
        XCTAssertEqual(ChatSuggestionNavigation.selection(in: rows, from: 100, moving: -10), 91)
        XCTAssertEqual(ChatSuggestionNavigation.selection(in: rows, from: 0, moving: -1), 102)
        XCTAssertEqual(ChatSuggestionNavigation.selection(in: rows, from: 102, moving: 1), 0)
    }
    func testMarkedTextOwnsReturnAndTextBindingTracksUTF16SelectionFallback() {
        var text = "",selection = NSRange(location:0,length:0),focused = false,calls = 0
        let field = NativeSearchTextField(text:Binding(get:{text},set:{text=$0}),selection:Binding(get:{selection},set:{selection=$0}),focused:Binding(get:{focused},set:{focused=$0}),placeholder:"Search") { _ in calls += 1;return true }
        let coordinator = field.makeCoordinator(),control = NSSearchField(),editor = NSTextView()
        editor.setMarkedText("かな",selectedRange:NSRange(location:2,length:0),replacementRange:NSRange(location:NSNotFound,length:0))
        XCTAssertTrue(editor.hasMarkedText());XCTAssertFalse(coordinator.control(control,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))));XCTAssertEqual(calls,0)
        for selector in [#selector(NSResponder.insertBacktab(_:)), #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageUp(_:))] {
            XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: selector))
        }
        XCTAssertEqual(calls, 0)
        control.stringValue = "😀 has:fi";coordinator.controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:control))
        XCTAssertEqual(text,"😀 has:fi");XCTAssertEqual(selection.location,text.utf16.count)
    }
}
