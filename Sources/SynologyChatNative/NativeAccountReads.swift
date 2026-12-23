import Foundation

/// Everything an account needs before its conversations can be shown.
struct NativeAccountReads {
    let users: [ChatUser]
    let channels: [ChatChannel]
    let permissions: ChatChannelPermissions?
    let display: ChatDisplaySettings?
    let regional: ChatRegionalDisplay?
    let sidebar: ChatSidebarSettings?
    let appearance: ChatAppearanceSettings?
    let names: ChatNameSettings?
    /// Only live updates need this, so the conversations do not wait for it.
    let version: Task<String, Error>

    /// Runs outside the main thread: closing the sign-in window keeps that one busy for a third of a second.
    static func load(_ api: ChatAPIClient) async throws -> Self {
        // A server whose certificate is refused must get no second request, so everything else waits for this one.
        try await api.discover()
        try Task.checkCancellation()
        let version = Task { try await api.runtimeVersion() }
        do {
            // None of these needs another one's answer, so they share one trip to the server.
            async let users = api.users()
            async let channels = api.channels()
            async let permissions = api.channelPermissions()
            async let display = api.displaySettings()
            async let regional = api.regionalDisplay()
            async let sidebar = api.sidebarSettings()
            async let appearance = api.appearanceSettings()
            async let names = api.nameSettings()
            return try await .init(users: users, channels: channels, permissions: try? permissions, display: try? display, regional: try? regional,
                                   sidebar: try? sidebar, appearance: try? appearance, names: try? names, version: version)
        } catch { version.cancel(); throw error }
    }
}
