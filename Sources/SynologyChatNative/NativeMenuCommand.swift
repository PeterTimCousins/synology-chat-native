import AppKit

/// Main-window actions in the menu bar. The menu owns each shortcut, so the matching
/// buttons have none. The quick switcher also has a key monitor, which handles its
/// shortcut before the menu bar sees it.
enum NativeMenuCommand: CaseIterable {
    case newConversation, newChannel, search, quickSwitcher, threads, savedMessages, reminders
    case nextConversation, previousConversation, nextUnread, previousUnread, back, forward, markAllRead, shortcuts
}

extension NativeChatPreviewModel {
    func canPerform(_ command: NativeMenuCommand) -> Bool {
        guard !signingOut else { return false }
        switch command {
        case .newConversation: return canInteract && !channelManagementBusy && !isEditingMessage
        case .newChannel: return canCreateNamedChannel && !isEditingMessage
        case .search: return connected && !isEditingMessage
        case .quickSwitcher: return canPresentQuickSwitcher
        case .threads, .savedMessages, .reminders: return connected
        case .nextConversation: return connected && !isEditingMessage && neighbour(1, unread: false) != nil
        case .previousConversation: return connected && !isEditingMessage && neighbour(-1, unread: false) != nil
        case .nextUnread, .previousUnread: return connected && !isEditingMessage && neighbour(1, unread: true) != nil
        case .back: return connected && !isEditingMessage && !visits.back.isEmpty
        case .forward: return connected && !isEditingMessage && !visits.forward.isEmpty
        case .markAllRead: return canInteract && !unreadConversations.isEmpty
        case .shortcuts: return true
        }
    }
}

extension MenuBuilder {
    static func makeFileMenu(titles: NativeMenuText, delegate: AnyObject?) -> NSMenu {
        let menu = NSMenu(title: titles.text("File"))
        add("New Conversation…", .newConversation, key: "n", to: menu, titles, delegate)
        add("New Channel…", .newChannel, to: menu, titles, delegate)
        menu.addItem(.separator())
        menu.addItem(withTitle: titles.text("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        return menu
    }

    static func makeGoMenu(titles: NativeMenuText, delegate: AnyObject?) -> NSMenu {
        let menu = NSMenu(title: titles.text("Go"))
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        add("Quick Switcher…", .quickSwitcher, key: "k", to: menu, titles, delegate)
        add("Back", .back, key: "[", to: menu, titles, delegate)
        add("Forward", .forward, key: "]", to: menu, titles, delegate)
        menu.addItem(.separator())
        add("Next Conversation", .nextConversation, key: down, modifiers: .option, to: menu, titles, delegate)
        add("Previous Conversation", .previousConversation, key: up, modifiers: .option, to: menu, titles, delegate)
        add("Next Unread", .nextUnread, key: down, modifiers: [.option, .shift], to: menu, titles, delegate)
        add("Previous Unread", .previousUnread, key: up, modifiers: [.option, .shift], to: menu, titles, delegate)
        add("Mark All as Read", .markAllRead, to: menu, titles, delegate)
        menu.addItem(.separator())
        add("Threads", .threads, to: menu, titles, delegate)
        add("Saved Messages", .savedMessages, to: menu, titles, delegate)
        add("Reminders", .reminders, to: menu, titles, delegate)
        menu.addItem(.separator())
        menu.addItem(withTitle: titles.text("Refresh"), action: #selector(AppDelegate.reload(_:)), keyEquivalent: "r").target = delegate
        return menu
    }

    static func addFindMenu(to editMenu: NSMenu, titles: NativeMenuText, delegate: AnyObject?) {
        let find = NSMenu(title: titles.text("Find"))
        editMenu.addItem(withTitle: find.title, action: nil, keyEquivalent: "").submenu = find
        add("Search Messages…", .search, key: "f", to: find, titles, delegate)
        editMenu.addItem(.separator())
    }

    static func add(_ title: String, _ command: NativeMenuCommand, key: String = "", modifiers: NSEvent.ModifierFlags = .command, to menu: NSMenu,
                            _ titles: NativeMenuText, _ delegate: AnyObject?) {
        let item = menu.addItem(withTitle: titles.text(title), action: #selector(AppDelegate.performNativeCommand(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.representedObject = command
        item.target = delegate
    }
}
