import AppKit

/// Main-window actions in the menu bar. The menu owns each shortcut, so the matching
/// buttons have none. The quick switcher also has a key monitor, which handles its
/// shortcut before the menu bar sees it.
enum NativeMenuCommand: CaseIterable {
    case newConversation, newChannel, search, quickSwitcher, threads, savedMessages, reminders
}

extension NativeChatPreviewModel {
    func canPerform(_ command: NativeMenuCommand) -> Bool {
        guard !signingOut else { return false }
        switch command {
        case .newConversation: return canInteract && !channelManagementBusy
        case .newChannel: return canCreateNamedChannel
        case .search: return connected && !isEditingMessage
        case .quickSwitcher: return canPresentQuickSwitcher
        case .threads, .savedMessages, .reminders: return connected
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
        add("Quick Switcher…", .quickSwitcher, key: "k", to: menu, titles, delegate)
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

    private static func add(_ title: String, _ command: NativeMenuCommand, key: String = "", to menu: NSMenu,
                            _ titles: NativeMenuText, _ delegate: AnyObject?) {
        let item = menu.addItem(withTitle: titles.text(title), action: #selector(AppDelegate.performNativeCommand(_:)), keyEquivalent: key)
        item.representedObject = command
        item.target = delegate
    }
}
