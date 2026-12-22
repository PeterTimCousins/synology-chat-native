import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeWindowFrameTests: XCTestCase {
    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    func testOnlyTheInstalledAppRemembersItsWindow() {
        XCTAssertEqual(NativeWindowFrame.autosaveName(bundleID: "com.costwisegroup.synology-chat-native.api"), "ChatNativeMainWindow")
        for other in ["com.costwisegroup.synology-chat-native.api-preview", "com.costwisegroup.synology-chat-native", Bundle.main.bundleIdentifier, nil] {
            XCTAssertNil(NativeWindowFrame.autosaveName(bundleID: other))
        }
        let window = window()
        NativeWindowFrame.restore(window, load: { _, _ in XCTFail("Tests have no saved frame"); return false }, remember: { _, _ in XCTFail() })
        XCTAssertEqual(window.frameAutosaveName, "")
    }

    func testFirstLaunchCentresAndLaterLaunchesUseTheSavedFrame() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let first = window(), centred = window()
        centred.center()
        var remembered: [NSRect] = []
        NativeWindowFrame.restore(first, name: "Main", load: { _, _ in false }, remember: { window, name in
            XCTAssertEqual(name, "Main"); remembered.append(window.frame)
        })
        XCTAssertEqual(first.frame, centred.frame)
        XCTAssertEqual(remembered, [centred.frame])

        let saved = NSRect(x: screen.minX + 40, y: screen.minY + 30, width: 820, height: 610)
        let second = window()
        NativeWindowFrame.restore(second, name: "Main", load: { window, _ in window.setFrame(saved, display: false); return true }, remember: { _, _ in })
        XCTAssertEqual(second.frame, saved)

        // AppKit applies the saved frame again when the window is named.
        let lost = NSRect(x: 90_000, y: 90_000, width: 820, height: 610)
        let third = window()
        NativeWindowFrame.restore(third, name: "Main", load: { _, _ in true }, remember: { window, _ in window.setFrame(lost, display: false) })
        XCTAssertTrue(screen.contains(third.frame))
        XCTAssertEqual(third.frame.size, saved.size)
    }

    func testSavedFramesStayOnAVisibleScreen() {
        let main = NSRect(x: 0, y: 0, width: 1440, height: 875), second = NSRect(x: 1440, y: 100, width: 1920, height: 1055)
        func visible(_ frame: NSRect, _ screens: [NSRect]? = nil) -> NSRect { NativeWindowFrame.visible(frame, on: screens ?? [main, second]) }
        let kept = NSRect(x: 1700, y: 200, width: 1200, height: 800)
        XCTAssertEqual(visible(kept), kept)
        XCTAssertEqual(visible(kept, [main]), NSRect(x: 240, y: 75, width: 1200, height: 800), "The second display was removed")
        XCTAssertEqual(visible(NSRect(x: 1300, y: 200, width: 1000, height: 700)).minX, 1440, "It joins the screen that shows most of it")
        XCTAssertEqual(visible(NSRect(x: -500, y: -500, width: 5000, height: 5000)), second)
        XCTAssertEqual(visible(kept, []), kept)
    }

    func testRestoredSizeSurvivesTheFirstLayout() async throws {
        let server = SessionTestServer(), model = server.model()
        await server.connect(model)
        defer { model.signOutLocally() }
        let window = window()
        window.alphaValue = 0
        window.contentViewController = NSHostingController(rootView: NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)))
        window.setContentSize(NSSize(width: 1120, height: 780))
        let saved = NSRect(x: 60, y: 60, width: 910, height: 640)
        NativeWindowFrame.restore(window, name: "Main", load: { window, _ in window.setFrame(saved, display: false); return true }, remember: { _, _ in })
        let restored = window.frame
        XCTAssertEqual(restored.size, saved.size)
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<20 { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
        XCTAssertEqual(window.frame, restored)
    }
}
