import AppKit

/// Remembers where the installed app's main window was. Previews, fixtures and tests
/// have no name to save under, so they always start at the default size.
@MainActor enum NativeWindowFrame {
    nonisolated static func autosaveName(bundleID: String?) -> String? {
        bundleID == "com.costwisegroup.synology-chat-native.api" ? "ChatNativeMainWindow" : nil
    }

    /// Call after the content and its default size are set, because both change the frame.
    static func restore(_ window: NSWindow, name: String? = autosaveName(bundleID: Bundle.main.bundleIdentifier),
                        load: (NSWindow, String) -> Bool = { $0.setFrameUsingName($1) },
                        remember: (NSWindow, String) -> Void = { $0.setFrameAutosaveName($1) }) {
        guard let name, load(window, name) else {
            window.center()
            if let name { remember(window, name) }
            return
        }
        // Naming the window applies the saved frame again, so correct it afterwards.
        remember(window, name)
        // The first screen holds the menu bar and is the fallback for a removed display.
        let frame = visible(window.frame, on: NSScreen.screens.map(\.visibleFrame))
        if frame != window.frame { window.setFrame(frame, display: false) }
    }

    /// Moves and shrinks a saved frame to fit the screen that shows most of it.
    nonisolated static func visible(_ frame: NSRect, on screens: [NSRect]) -> NSRect {
        func shown(_ screen: NSRect) -> CGFloat {
            let part = frame.intersection(screen)
            return part.width * part.height
        }
        guard var screen = screens.first else { return frame }
        for other in screens where shown(other) > shown(screen) { screen = other }
        var result = frame
        result.size.width = min(frame.width, screen.width); result.size.height = min(frame.height, screen.height)
        result.origin.x = min(max(frame.minX, screen.minX), screen.maxX - result.width)
        result.origin.y = min(max(frame.minY, screen.minY), screen.maxY - result.height)
        return result
    }
}
