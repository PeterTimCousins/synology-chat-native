import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeMenuCommandTests: XCTestCase {
    private let titles = NativeMenuText(native: true, language: .english, bundle: nil)
    /// The commands that open a window. The others change the conversation.
    private let windowCommands: [NativeMenuCommand] = [.newConversation, .newChannel, .search, .quickSwitcher, .threads, .savedMessages, .reminders, .shortcuts]
    private func items(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }
    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        let model = server.model()
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        return model
    }

    func testMenusNameEachActionAndUseEachShortcutOnce() throws {
        let delegate = AppDelegate()
        let file = MenuBuilder.makeFileMenu(titles: titles, delegate: delegate)
        let edit = MenuBuilder.makeEditMenu(titles: titles, delegate: delegate)
        let go = MenuBuilder.makeGoMenu(titles: titles, delegate: delegate)
        XCTAssertEqual(file.items.map(\.title), ["New Conversation…", "New Channel…", "", "Close Window"])
        XCTAssertEqual(go.items.map(\.title), ["Quick Switcher…", "Back", "Forward", "", "Next Conversation", "Previous Conversation", "Next Unread", "Previous Unread", "Mark All as Read", "",
                                              "Threads", "Saved Messages", "Reminders", "", "Refresh"])
        XCTAssertEqual(edit.item(withTitle: "Find")?.submenu?.items.map(\.title), ["Search Messages…"])

        let all = [file, edit, go, MenuBuilder.makeHelpMenu(titles: titles, delegate: delegate)].flatMap(items)
        let commands = all.filter { $0.representedObject is NativeMenuCommand }
        XCTAssertEqual(Set(commands.compactMap { $0.representedObject as? NativeMenuCommand }).count, NativeMenuCommand.allCases.count)
        for item in commands {
            XCTAssertTrue(item.target === delegate)
            XCTAssertTrue(delegate.responds(to: item.action))
            XCTAssertFalse(delegate.validateMenuItem(item), "\(item.title) needs the main window")
        }
        let keys = Dictionary(grouping: all.filter { !$0.keyEquivalent.isEmpty }, by: \.keyEquivalent)
        let shortcuts = all.filter { !$0.keyEquivalent.isEmpty }.map { "\($0.keyEquivalentModifierMask.rawValue) \($0.keyEquivalent)" }
        XCTAssertEqual(Set(shortcuts).count, shortcuts.count, "Each shortcut belongs to one command")
        for (key, title) in ["n": "New Conversation…", "f": "Search Messages…", "k": "Quick Switcher…", "r": "Refresh"] {
            XCTAssertEqual(keys[key]?.map(\.title), [title])
        }
        XCTAssertNil(MenuBuilder.makeEditMenu(titles: .init(native: false, language: .english, bundle: nil)).item(withTitle: "Find"),
                     "The web wrapper keeps its own menus")
    }

    func testCommandsFollowTheConnectionPermissionsAndOpenEditor() async throws {
        let server = SessionTestServer()
        server.acls = ["channel_create"]
        let model = server.model()
        XCTAssertEqual(NativeMenuCommand.allCases.filter { model.canPerform($0) }, [.shortcuts], "Nothing else works before signing in")
        await server.connect(model)
        defer { model.signOutLocally() }
        try await server.wait("live") { model.liveStatus == .live && model.canPerform(.newChannel) }
        XCTAssertTrue(windowCommands.allSatisfy { model.canPerform($0) })
        let owner = UUID()
        model.beginMessageEditing(owner: owner)
        XCTAssertFalse(model.canPerform(.search)); XCTAssertFalse(model.canPerform(.quickSwitcher))
        model.endMessageEditing(owner: owner)
        model.liveStatus = .offline
        XCTAssertFalse(model.canPerform(.newConversation)); XCTAssertFalse(model.canPerform(.newChannel))
        XCTAssertTrue(model.canPerform(.search), "Loaded history can still be searched")
        model.signOutLocally()
        XCTAssertEqual(NativeMenuCommand.allCases.filter { model.canPerform($0) }, [.shortcuts])
    }

    private func mount(_ model: NativeChatPreviewModel) async throws -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1050, height: 730), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        return (window, host)
    }

    func testMainWindowButtonsLeaveTheShortcutsToTheMenuBar() async throws {
        let server = SessionTestServer(), model = try await connected(server)
        defer { model.signOutLocally() }
        let (window, _) = try await mount(model)
        defer { window.contentView = nil; window.close() }
        func pressed(_ key: String, _ code: UInt16) throws -> Bool {
            window.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)))
        }
        for (key, code) in [("n", 45), ("f", 3), ("k", 40), ("r", 15)] as [(String, UInt16)] {
            XCTAssertFalse(try pressed(key, code), "Command-\(key) must reach the menu bar")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(window.attachedSheet)
    }

    func testEachCommandOpensItsWindow() async throws {
        let server = SessionTestServer()
        server.acls = ["channel_create"]
        for command in windowCommands {
            let model = try await connected(server)
            defer { model.signOutLocally() }
            try await server.wait("permissions") { model.canPerform(command) }
            let (window, host) = try await mount(model)
            defer { window.contentView = nil; window.close() }
            XCTAssertNil(window.attachedSheet)
            model.menuCommands.send(command)
            for _ in 0..<100 where window.attachedSheet == nil { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 20_000_000) }
            window.attachedSheet?.alphaValue = 0
            XCTAssertNotNil(window.attachedSheet, "\(command)")
        }
    }
}
