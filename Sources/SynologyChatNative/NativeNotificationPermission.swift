import AppKit

enum NativeNotificationPermission {
    /// Notifications in System Settings, at this app when macOS knows it.
    static func settingsURL(bundleID: String?) -> URL {
        var parts = URLComponents(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        if let bundleID { parts.queryItems = [URLQueryItem(name: "id", value: bundleID)] }
        return parts.url!
    }

    @MainActor static func openSystemSettings() {
        NSWorkspace.shared.open(settingsURL(bundleID: Bundle.main.bundleIdentifier))
    }
}
