import AppKit

@MainActor enum NativeApplicationQuit {
    static let confirmedNotification = Notification.Name("ChatNativeApplicationQuitConfirmed")
    /// A second review can still keep the app open. Its window then has to come back.
    static let cancelledNotification = Notification.Name("ChatNativeApplicationQuitCancelled")
    private static var sheetObserver: NSObjectProtocol?
    /// AppKit refuses a log out, restart, shut down or Quit in the Dock while a sheet is open, without asking the app.
    /// With this the app is asked, and `applicationShouldTerminate` still reviews unfinished work.
    static func allowQuittingWithSheets() {
        guard sheetObserver == nil else { return }
        sheetObserver = NotificationCenter.default.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { notification in
            guard let parent = notification.object as? NSWindow else { return }
            // The sheet is attached only after this notification.
            DispatchQueue.main.async { [weak parent] in parent?.attachedSheet?.preventsApplicationTerminationWhenModal = false }
        }
    }
    /// Review while all sheets and their editor hosts still exist. A rejected
    /// quit must not dismiss a thread, picker, or any unsaved editor.
    @discardableResult static func request(confirm: @MainActor () -> Bool,
        dismissPresentations: @MainActor () -> Void = {
            for window in NSApp.windows {
                if let sheet = window.attachedSheet { window.endSheet(sheet,returnCode:.cancel) }
            }
            if NSApp.modalWindow != nil { NSApp.abortModal() }
        }, terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) -> Bool {
        guard confirm() else { return false }
        // Retire SwiftUI presentation bindings before AppKit ends their sheets;
        // otherwise a nested sign-in sheet can immediately attach again.
        NotificationCenter.default.post(name: confirmedNotification, object: nil)
        dismissPresentations()
        DispatchQueue.main.async { terminate() }
        return true
    }
}
