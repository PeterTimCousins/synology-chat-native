import AppKit
import SwiftUI

/// Keep the thread shortcut in the accessibility tree of both timeline readers.
struct NativeReplyCountButton: NSViewRepresentable {
    let count: Int64?
    let latestReply: String?
    var unread = 0
    let openThread: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    final class Button: NSButton {
        var openThread: (() -> Void)?

        @objc func open() {
            guard isEnabled else { return }
            openThread?()
        }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, let openThread else { return false }
            openThread()
            return true
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.setButtonType(.momentaryPushIn)
        button.isBordered = false
        button.font = .systemFont(ofSize: 12, weight: .semibold)
        button.contentTintColor = NSColor(NativeChatColors.accent)
        button.imagePosition = .imageLeading
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.target = button
        button.action = #selector(Button.open)
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.openThread = openThread
        let open = NativeLocalizedStrings.text("Open thread")
        let new = unread > 0 ? NativeLocalizedStrings.count("%lld unread", Int64(unread)) : nil
        button.title = [count.map { NativeLocalizedStrings.count("%lld replies", $0) } ?? open, new].compactMap { $0 }.joined(separator: " · ")
        button.image = NSImage(systemSymbolName: unread > 0 ? "text.bubble.fill" : "bubble.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        button.setAccessibilityLabel(count.map { NativeLocalizedStrings.count("Open thread with %lld replies", $0) } ?? open)
        let value = [new, latestReply].compactMap { $0 }.joined(separator: ", ")
        button.setAccessibilityValue(value.isEmpty ? nil : value)
        button.toolTip = open
        button.isEnabled = isEnabled
    }

    static func dismantleNSView(_ button: Button, coordinator: ()) {
        button.openThread = nil
    }
}
