import AppKit
import SwiftUI

/// Both the row menu and the keyboard reader use these same actions and eligibility checks.
struct NativeMessageCommands {
    struct Command {
        let title: String
        var enabled = true
        var startsGroup = false
        var destructive = false
        var operationID: UUID? = nil
        let perform: () -> Void
    }

    /// A line between groups that have commands.
    static func grouped(_ groups: [[Command]]) -> [Command] {
        var result: [Command] = []
        for group in groups {
            for (index, command) in group.enumerated() {
                var command = command
                if index == 0, !result.isEmpty { command.startsGroup = true }
                result.append(command)
            }
        }
        return result
    }

    let links: [NativeInlineLink]
    let openLink: (NativeInlineLink) -> Void
    let commands: [Command]
    var copyLink: (URL) -> Void = { url in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    /// Each web address once, in message order. People, hashtags and dates have no address to share.
    var webLinks: [NativeInlineLink] {
        var known: Set<String> = []
        return links.filter { ChatMessageLinks.webURL($0.destination.absoluteString) != nil && known.insert($0.destination.absoluteString).inserted }
    }

    /// Two named links can hide different addresses, so the menu shows both.
    static func copyTitle(_ link: NativeInlineLink) -> String {
        let address = link.destination.absoluteString
        let short = address.count > 80 ? String(address.prefix(50)) + "…" + String(address.suffix(29)) : address
        return link.label == address ? short : plainExcerpt(link.label) + " · " + short
    }

    /// A label can say anything, so a web address is shown before it opens.
    static func openTitle(_ link: NativeInlineLink) -> String {
        ChatMessageLinks.webURL(link.destination.absoluteString) == nil ? link.label : copyTitle(link)
    }

    static func excerpt(_ message: String, mentions: [Int64: String]) -> String {
        func firstText(_ blocks: [ChatMessageFormatting.Block]) -> String? {
            for block in blocks {
                if let children = block.children {
                    if let text = firstText(children) { return text }
                    continue
                }
                let text = block.kind == .code ? block.text : String(ChatMessageFormatting.inline(block.text, mentions: mentions).characters)
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
            }
            return nil
        }
        return plainExcerpt(firstText(ChatMessageFormatting.blocks(message)) ?? "")
    }

    static func plainExcerpt(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 80 ? String(line.prefix(79)) + "…" : line
    }

    @ViewBuilder var items: some View {
        if !links.isEmpty {
            Menu("Open link") {
                ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                    Button { openLink(link) } label: { Text(verbatim: Self.openTitle(link)) }
                }
            }
        }
        let copyable = webLinks
        if copyable.count == 1 {
            Button("Copy link") { copyLink(copyable[0].destination) }
        } else if !copyable.isEmpty {
            Menu("Copy link") {
                ForEach(Array(copyable.enumerated()), id: \.offset) { _, link in
                    Button { copyLink(link.destination) } label: { Text(verbatim: Self.copyTitle(link)) }
                }
            }
        }
        ForEach(commands, id: \.title) { command in
            if command.startsGroup { Divider() }
            Button(role: command.destructive ? .destructive : nil, action: command.perform) {
                Text(LocalizedStringKey(command.title))
            }.disabled(!command.enabled)
        }
    }

    /// A menu can remain open across a model update. Look up the selected
    /// action again in the original mounted row before invoking it.
    @MainActor func keyboardMenu(current: @escaping () -> Self?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if !links.isEmpty {
            let parent = menu.addItem(withTitle: NativeLocalizedStrings.text("Open link"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for link in links {
                submenu.addItem(ActionItem(title: Self.openTitle(link)) {
                    guard let latest = current(), latest.links.contains(link) else { return }
                    latest.openLink(link)
                })
            }
            parent.submenu = submenu
        }
        let copyable = webLinks
        func copyItem(_ link: NativeInlineLink, title: String) -> NSMenuItem {
            ActionItem(title: title) {
                guard let latest = current(), latest.webLinks.contains(where: { $0.destination == link.destination }) else { return }
                latest.copyLink(link.destination)
            }
        }
        if copyable.count == 1 {
            menu.addItem(copyItem(copyable[0], title: NativeLocalizedStrings.text("Copy link")))
        } else if !copyable.isEmpty {
            let parent = menu.addItem(withTitle: NativeLocalizedStrings.text("Copy link"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for link in copyable { submenu.addItem(copyItem(link, title: Self.copyTitle(link))) }
            parent.submenu = submenu
        }
        for command in commands {
            if command.startsGroup { menu.addItem(.separator()) }
            let key = command.title
            let operationID = command.operationID
            let item = ActionItem(title: NativeLocalizedStrings.text(key)) {
                guard let latest = current()?.commands.first(where: { $0.title == key && $0.operationID == operationID }), latest.enabled else { return }
                latest.perform()
            }
            item.isEnabled = command.enabled
            menu.addItem(item)
        }
        return menu
    }

    @MainActor private final class ActionItem: NSMenuItem {
        let invoke: () -> Void
        init(title: String, invoke: @escaping () -> Void) {
            self.invoke = invoke
            super.init(title: title, action: #selector(selectItem), keyEquivalent: "")
            target = self
        }
        required init(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        @objc private func selectItem() { invoke() }
    }
}
