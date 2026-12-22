import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

final class NativeEmojiPickerNavigationTests: XCTestCase {
    func testContinuousGridSeparatesRecentCopiesAndCrossesPartialSectionRows() throws {
        let recent = [ChatReactionKind.smile, .heart], grid = NativeEmojiGrid(query: "", recent: recent, tones: [:])
        XCTAssertEqual(grid.rows.filter { $0.items.isEmpty }.map { $0.id.section }, ["recent"] + ChatReactionKind.categories)
        let recentRow = try XCTUnwrap(grid.rows.first { $0.id.section == "recent" && !$0.items.isEmpty })
        let people = try XCTUnwrap(grid.rows.first { $0.id.section == "people" && !$0.items.isEmpty })
        XCTAssertEqual(grid.viewport(offset: people.top-1, height: 250)?.leading, .header("people"))
        XCTAssertEqual(grid.viewport(offset: people.top, height: 250)?.leading, people.id)
        let lastRecent = NativeEmojiGrid.Choice(row: recentRow.id, emoji: .heart)
        XCTAssertEqual(grid.choice(for: .right, selected: lastRecent, leading: nil)?.emoji, people.items.first)
        let below = try XCTUnwrap(grid.choice(for: .down, selected: lastRecent, leading: nil))
        XCTAssertEqual(below, NativeEmojiGrid.Choice(row: people.id, emoji: people.items[1]))
        XCTAssertEqual(grid.choice(for: .up, selected: below, leading: nil), lastRecent)
        let copies = grid.rows.filter { $0.items.contains(.smile) }
        XCTAssertEqual(copies.map { $0.id.section }, ["recent", "people"])
        XCTAssertEqual(Set(grid.rows.map(\.id)).count, grid.rows.count)
    }

    func testGlobalSearchAndTonedSectionsKeepTheirOwnResultOrder() throws {
        let browse = NativeEmojiGrid(query: "  ", recent: [], tones: [.people: 3])
        XCTAssertFalse(browse.searching)
        XCTAssertEqual(browse.rows.first?.id, .header("people"))
        let hands = browse.rows.flatMap(\.items).filter { $0.rawValue.hasPrefix("thumbsup") }
        XCTAssertEqual(hands.map(\.rawValue), ["thumbsup_tone3"])
        let search = NativeEmojiGrid(query: "thumbsup", recent: [.thumbsUp], tones: [.people: 3])
        XCTAssertTrue(search.searching)
        XCTAssertTrue(search.rows.allSatisfy { $0.id.section == "search" && !$0.items.isEmpty })
        XCTAssertEqual(search.rows.flatMap(\.items), ChatReactionKind.matching(query: "thumbsup", category: nil, skinTone: 3))
        XCTAssertEqual(search.choice(for: .submit, selected: nil, leading: nil)?.emoji, .thumbsUp)
    }
    func testPeopleAndActivityFilterIndependentlyWhileSearchAndRecentsKeepExactVariants() throws {
        let recent = try XCTUnwrap(ChatReactionKind(rawValue: "swimmer_tone1"))
        let tones: [ChatEmojiToneSection: Int] = [.people: 2, .activity: 5]
        let browse = NativeEmojiGrid(query: "", recent: [recent], tones: tones)
        func names(_ category: String, prefix: String) -> [String] {
            browse.rows.filter { $0.id.section == category }.flatMap(\.items).map(\.rawValue).filter { $0.hasPrefix(prefix) }
        }
        XCTAssertEqual(names("people", prefix: "thumbsup"), ["thumbsup_tone2"])
        XCTAssertEqual(names("activity", prefix: "swimmer"), ["swimmer_tone5"])
        XCTAssertEqual(names("recent", prefix: "swimmer"), ["swimmer_tone1"])
        let search = NativeEmojiGrid(query: "swimmer", recent: [recent], tones: tones)
        XCTAssertEqual(Set(search.rows.flatMap(\.items).map(\.skinTone)), Set(0...5))
    }

    @MainActor func testScrollingAndChoosingCategoriesKeepsTheBrowsePositionThroughSearch() async throws {
        _ = NSApplication.shared
        let preferences = ChatEmojiPreferences(defaults: nil)
        preferences.activate(scope: String(repeating: "a", count: 64))
        preferences.record(.smile)
        var chosen: [ChatReactionKind] = []
        let host = NSHostingView(rootView: NativeReactionPicker(preferences: preferences) { chosen.append($0) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.close() }

        func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            if let match = view as? T { return [match] }
            return view.subviews.flatMap { descendants(type, in: $0) }
        }
        func settle() async throws {
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        }
        try await settle()
        let scroll = try XCTUnwrap(descendants(NSScrollView.self, in: host).first)
        // macOS 27 draws SwiftUI menu pickers without an AppKit popup, so an in-process test cannot
        // choose from them there. Scrolling, search and keyboard choices are checked on every version.
        let menu = descendants(NSPopUpButton.self, in: host).first { $0.itemTitles.contains("Nature") }
        if #unavailable(macOS 27.0) { XCTAssertNotNil(menu) }
        let field = try XCTUnwrap(descendants(NSSearchField.self, in: host).first)
        let coordinator = try XCTUnwrap(field.delegate as? NativeEmojiPickerSearchField.Coordinator)
        if let menu { for (category, level) in [("People", 2), ("Activity", 5)] {
            let index = try XCTUnwrap(menu.itemTitles.firstIndex(of: category))
            menu.menu?.performActionForItem(at: index)
            try await settle()
            XCTAssertEqual(menu.title, category)
            let tone = try XCTUnwrap(descendants(NSPopUpButton.self, in: host).first {
                $0.itemTitles.first == "Default tone" && !$0.visibleRect.isEmpty
            })
            XCTAssertEqual(tone.itemTitles.count, 6)
            tone.menu?.performActionForItem(at: level)
            try await settle()
        } } else {
            preferences.setSkinTone(2, for: .people)
            preferences.setSkinTone(5, for: .activity)
            try await settle()
        }
        XCTAssertEqual(preferences.skinTone(for: .people), 2)
        XCTAssertEqual(preferences.skinTone(for: .activity), 5)
        XCTAssertEqual(preferences.recent, [.smile])
        let grid = NativeEmojiGrid(query: "", recent: preferences.recent, tones: preferences.skinTones)
        func top(_ category: String) throws -> CGFloat {
            try XCTUnwrap(grid.rows.first { $0.id == .header(category) }).top
        }
        let flagsIndex = try menu.map { try XCTUnwrap($0.itemTitles.firstIndex(of: "Flags")) }
        if let menu, let flagsIndex {
            menu.menu?.performActionForItem(at: flagsIndex)
            try await settle()
            XCTAssertEqual(scroll.contentView.bounds.minY, try top("flags"), accuracy: 1)
        }
        let natureOffset = try top("nature") + 171
        scroll.contentView.scroll(to: NSPoint(x: 0, y: natureOffset))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        if let menu { XCTAssertEqual(menu.title, "Nature") }
        func edit(_ query: String) {
            field.stringValue = query
            coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        edit("rocket")
        XCTAssertTrue(coordinator.parent.command(.submit))
        edit("nothingmatchesxyz")
        XCTAssertTrue(coordinator.parent.command(.submit))
        XCTAssertEqual(chosen.map(\.rawValue), ["rocket"])

        let hearts = ChatReactionKind.matching(query: "heart", category: nil, skinTone: 0)
        let second = try XCTUnwrap(hearts.dropFirst().first)
        edit("heart")
        XCTAssertTrue(coordinator.parent.command(.down))
        XCTAssertTrue(coordinator.parent.command(.right))
        try await settle()
        XCTAssertTrue(coordinator.parent.command(.submit))
        XCTAssertEqual(chosen.last, second)
        edit("")
        try await settle()
        if let menu { XCTAssertEqual(menu.title, "Nature") }
        XCTAssertEqual(scroll.contentView.bounds.minY, natureOffset, accuracy: 1)
        guard let menu, let flagsIndex else { return }
        menu.menu?.performActionForItem(at: flagsIndex)
        XCTAssertTrue(coordinator.parent.command(.submit))
        XCTAssertEqual(chosen.last, grid.rows.first { $0.id.section == "flags" && !$0.items.isEmpty }?.items.first)
    }

    func testVerticalNavigationStartsAtResultEdges() {
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: nil, count: 19, command: .down), 0)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: nil, count: 19, command: .up), 18)
        XCTAssertNil(NativeEmojiPickerNavigation.move(selected: nil, count: 19, command: .left))
        XCTAssertNil(NativeEmojiPickerNavigation.move(selected: nil, count: 19, command: .right))
    }
    func testGridMovementAndShortLastRowStayInsideResults() {
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 3, count: 19, command: .down), 11)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 11, count: 19, command: .down), 18)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 18, count: 19, command: .down), 18)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 18, count: 19, command: .up), 10)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 0, count: 19, command: .up), 0)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 0, count: 19, command: .left), 0)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 18, count: 19, command: .right), 18)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 7, count: 19, command: .right), 8)
    }
    func testEmptyResultsAndStaleSelectionCannotIndexOutsideNewQuery() {
        XCTAssertNil(NativeEmojiPickerNavigation.move(selected: 2, count: 0, command: .down))
        XCTAssertNil(NativeEmojiPickerNavigation.move(selected: 2, count: 3, columns: 0, command: .down))
        XCTAssertNil(NativeEmojiPickerNavigation.submissionIndex(selected: 2, count: 0))
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 45, count: 2, command: .down), 0)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: -1, count: 2, command: .up), 1)
        XCTAssertEqual(NativeEmojiPickerNavigation.submissionIndex(selected: 45, count: 2), 0)
        XCTAssertEqual(NativeEmojiPickerNavigation.submissionIndex(selected: nil, count: 2), 0)
        XCTAssertEqual(NativeEmojiPickerNavigation.submissionIndex(selected: 1, count: 2), 1)
    }
    func testThreeColumnStickerGridUsesItsOwnStrideAndBounds() {
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: nil, count: 8, columns: 3, command: .down), 0)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 1, count: 8, columns: 3, command: .down), 4)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 4, count: 8, columns: 3, command: .down), 7)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 7, count: 8, columns: 3, command: .down), 7)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 7, count: 8, columns: 3, command: .up), 4)
        XCTAssertEqual(NativeEmojiPickerNavigation.move(selected: 2, count: 2, columns: 3, command: .up), 1)
    }
}

@MainActor final class NativeEmojiPickerSearchFieldTests: XCTestCase {
    func testDelegateRoutesOnlyPickerCommandsAndLeavesTabToNativeFocus() {
        _ = NSApplication.shared
        var text = "", focused = false, commands: [NativeEmojiPickerNavigation.Command] = []
        let field = NativeEmojiPickerSearchField(text: Binding(get: { text }, set: { text = $0 }),
            focused: Binding(get: { focused }, set: { focused = $0 }), label: "Search reactions") {
                commands.append($0); return true
            }
        let coordinator = field.makeCoordinator(), control = NSSearchField(), editor = NSTextView()
        for selector in [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveRight(_:)),
                         #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveLeft(_:)),
                         #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:))] {
            XCTAssertTrue(coordinator.control(control, textView: editor, doCommandBy: selector))
        }
        XCTAssertEqual(commands, [.down, .right, .up, .left, .submit, .cancel])
        XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:))))
        XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.moveWordLeft(_:))))
    }
    func testMarkedCompositionKeepsReturnAndArrowsInFieldEditor() {
        var text = "", focused = false, calls = 0
        let field = NativeEmojiPickerSearchField(text: Binding(get: { text }, set: { text = $0 }),
            focused: Binding(get: { focused }, set: { focused = $0 }), label: "Search emoji") { _ in calls += 1; return true }
        let coordinator = field.makeCoordinator(), control = NSSearchField(), editor = NSTextView()
        editor.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.moveDown(_:)), #selector(NSResponder.cancelOperation(_:))] {
            XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: selector))
        }
        XCTAssertEqual(calls, 0)
        control.stringValue = "😀 heart"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: control))
        XCTAssertEqual(text, "😀 heart")
    }
    func testCommandHandlerCanPreserveOrdinaryHorizontalSearchEditing() {
        _ = NSApplication.shared
        var text = "heart", focused = false
        let field = NativeEmojiPickerSearchField(text: Binding(get: { text }, set: { text = $0 }),
            focused: Binding(get: { focused }, set: { focused = $0 }), label: "Search emoji") {
                $0 != .left && $0 != .right
            }
        let coordinator = field.makeCoordinator(), control = NSSearchField(), editor = NSTextView()
        XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
        XCTAssertFalse(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.moveRight(_:))))
        XCTAssertTrue(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
    }
}
