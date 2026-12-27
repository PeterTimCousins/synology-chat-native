import AppKit

/// Says what a list shows while the keyboard stays in a text field, where VoiceOver would not notice it.
@MainActor enum NativeAnnouncement {
#if DEBUG
    static var onPost: ((String) -> Void)?
#endif
    private static var waiting: Task<Void, Never>?

    /// While someone is typing, only the last result is worth hearing, and after the typed letter.
    static func post(_ text: String?, afterTyping: Bool = false) {
        waiting?.cancel(); waiting = nil
        guard let text, !text.isEmpty else { return }
        guard afterTyping else { say(text); return }
        waiting = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if !Task.isCancelled { say(text) }
        }
    }
    private static func say(_ text: String) {
#if DEBUG
        onPost?(text)
#endif
        NSAccessibility.post(element: NSApp?.mainWindow ?? NSApplication.shared, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
