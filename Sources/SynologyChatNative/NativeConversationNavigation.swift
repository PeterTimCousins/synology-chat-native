import SwiftUI

/// Conversations opened in this session, for Back and Forward.
struct NativeConversationVisits: Equatable {
    private(set) var back: [Int64] = []
    private(set) var forward: [Int64] = []
    private var stepping = false

    /// Any other way of opening a conversation starts a new line of visits.
    mutating func move(from previous: Int64?, to next: Int64?) {
        guard !stepping, let previous, previous != next else { return }
        back = back.filter { $0 != previous }.suffix(49) + [previous]
        forward = []
    }
    /// Returns where to go, leaving out conversations that cannot be opened any more.
    mutating func step(_ direction: Int, from current: Int64?, open: (Int64) -> Bool) -> Int64? {
        var source = direction < 0 ? back : forward
        while let target = source.popLast() {
            guard target != current, open(target) else { continue }
            if direction < 0 { back = source; if let current { forward.append(current) } }
            else { forward = source; if let current { back.append(current) } }
            return target
        }
        if direction < 0 { back = [] } else { forward = [] }
        return nil
    }
    mutating func beginStep() { stepping = true }
    mutating func endStep() { stepping = false }
}

extension NativeChatPreviewModel {
    /// In the order of the sidebar, also when a section is folded.
    private var sidebarOrder: [ChatChannel] { sidebarSections(query: "").flatMap(\.channels) }

    /// The next conversation above or below. Looking for unread ones continues at the other end.
    func neighbour(_ direction: Int, unread: Bool) -> Int64? {
        let order = sidebarOrder
        guard !order.isEmpty else { return nil }
        let start = order.firstIndex { $0.id == selection } ?? (direction > 0 ? -1 : order.count)
        if !unread {
            let next = start + direction
            return order.indices.contains(next) ? order[next].id : nil
        }
        for step in 1...order.count {
            let index = ((start + direction * step) % order.count + order.count) % order.count
            if order[index].id != selection, order[index].sidebarUnreadCount > 0 { return order[index].id }
        }
        return nil
    }
    var unreadConversations: Set<Int64> { Set(sidebarOrder.filter { $0.sidebarUnreadCount > 0 }.map(\.id)) }

    func visit(_ direction: Int) {
        guard !isEditingMessage else { return }
        var visits = visits
        let target = visits.step(direction, from: selection, open: canReturn)
        // Also without a target: the conversations that cannot be opened are forgotten, so the command turns grey.
        self.visits = visits
        guard let target else { return }
        self.visits.beginStep(); selectConversation(target); self.visits.endStep()
    }

    /// Text that was written but not sent, in a conversation that is not open.
    func hasUnsentDraft(_ channel: ChatChannel) -> Bool {
        channel.id != selection && (hasRecoveredEdit(in: channel.id) || drafts[channel.id]?.contains { !$0.isWhitespace } == true
            || threadDrafts.contains { root, text in threadDraftChannelIDs[root] == channel.id && text.contains { !$0.isWhitespace } })
    }

    /// Commands that change the conversation in the main window. Others open a window of their own.
    func navigate(_ command: NativeMenuCommand) {
        switch command {
        case .nextConversation: if let id = neighbour(1, unread: false) { selectConversation(id) }
        case .previousConversation: if let id = neighbour(-1, unread: false) { selectConversation(id) }
        case .nextUnread: if let id = neighbour(1, unread: true) { selectConversation(id) }
        case .previousUnread: if let id = neighbour(-1, unread: true) { selectConversation(id) }
        case .back: visit(-1)
        case .forward: visit(1)
        case .markAllRead: Task { await markRead(unreadConversations) }
        default: break
        }
    }
}

struct NativeKeyboardShortcutsView: View {
    @Environment(\.dismiss) private var dismiss
    static let groups: [(String, [(String, String)])] = [
        ("Go to", [("Quick switcher", "⌘K"), ("Next conversation", "⌥↓"), ("Previous conversation", "⌥↑"), ("Next unread", "⌥⇧↓"), ("Previous unread", "⌥⇧↑"),
                   ("Back", "⌘["), ("Forward", "⌘]"), ("Search messages", "⌘F")]),
        ("Write", [("Edit your last message", "↑"), ("New line", "⇧↩"), ("Bold", "⌘B"), ("Italic", "⌘I"), ("Code block", "⇧⌘C"), ("New conversation", "⌘N")]),
        ("App", [("Settings", "⌘,"), ("Refresh", "⌘R"), ("Larger or smaller", "⌘+  ⌘−"), ("Close window", "⌘W"), ("Keyboard shortcuts", "⌘/")])
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Keyboard shortcuts").nativeDialogTitle()
                Spacer()
                NativeCloseButton { dismiss() }.keyboardShortcut(.cancelAction)
            }.nativeDialogBar()
            Divider().overlay(NativeChatColors.separator)
            VStack(alignment: .leading, spacing: 16) {
                ForEach(Self.groups, id: \.0) { title, shortcuts in
                    NativeSettingsSection(title) {
                        VStack(spacing: 6) {
                            ForEach(shortcuts, id: \.0) { name, keys in
                                HStack {
                                    Text(verbatim: NativeLocalizedStrings.text(name))
                                    Spacer()
                                    Text(verbatim: keys).foregroundColor(NativeChatColors.muted)
                                }.font(.nativeInterface).accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
            }.padding(20)
        }.frame(width: 440).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
    }
}
