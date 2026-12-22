import AppKit

@MainActor enum NativeApplicationQuit {
    static let confirmedNotification = Notification.Name("ChatNativeApplicationQuitConfirmed")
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
