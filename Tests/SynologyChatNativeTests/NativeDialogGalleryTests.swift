import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Draws the dialogs, side windows and settings with made-up people, in both themes.
/// Set NATIVE_EVIDENCE to a folder to keep the pictures.
@MainActor final class NativeDialogGalleryTests: XCTestCase {
    private final class LoginItem: NativeLoginItemService {
        var state = NativeLoginItemState.disabled
        func setEnabled(_ enabled: Bool) async throws {}
    }

    private func model() async throws -> NativeChatPreviewModel {
        func person(_ id: Int, _ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
            ["user_id": id, "username": name.lowercased(), "nickname": name, "type": "human", "human_type": "dsm", "status": "online"].merging(more) { _, new in new }
        }
        func message(_ id: Int, _ creator: Int, _ text: String, _ more: [String: Any] = [:]) -> [String: Any] {
            SessionTestServer.post(id, in: 23).merging(["creator_id": creator, "message": text, "create_at": 1_798_000_000_000 + id * 60_000]) { _, new in new }.merging(more) { _, new in new }
        }
        let server = SessionTestServer()
        server.users = [person(1, "Synobot", ["type": "bot", "bot_type": "synobot"]), person(10, "Sam"), person(11, "Ann"), person(12, "Ben", ["status": "offline"]), person(13, "Cara")]
        server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
                           SessionTestServer.channel(23, more: ["name": "design-review", "purpose": "Weekly design review", "creator_id": 10]),
                           SessionTestServer.channel(24, type: "private", more: ["name": "release-planning"]),
                           SessionTestServer.channel(31, type: "anonymous", more: ["name": ""])]
        server.members = [5: [10], 23: [10, 11, 12], 24: [10, 11], 31: [10, 11]]
        let root = message(1, 11, "Morning all. The new sidebar is ready to look at.", ["comment_count": 2])
        server.posts[23] = [message(4, 10, "Yes, on it now."), root]
        server.answers["SYNO.Chat.Post.list"] = { fields in
            guard fields["thread_id"] == "1" else { return nil }
            return ["posts": [message(3, 10, "I will look after lunch.", ["thread_id": 1]), message(2, 12, "Looks good to me.", ["thread_id": 1]), root]]
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }

    /// Dialogs paint the page colour up to their edge, in the theme of the window.
    private func draw<V: View>(_ name: String, _ view: V, loads: Bool = false, edge color: Color = NativeChatColors.canvas, file: StaticString = #filePath, line: UInt = #line) async throws {
        for style in [ChatAppearanceStyle.dark, .light] {
            let themed = view.environment(\.nativeChatStyle, style).environment(\.colorScheme, style.colorScheme)
            let measure = NSHostingView(rootView: AnyView(themed)); measure.layoutSubtreeIfNeeded()
            // Only one copy of a dialog can load at a time.
            if loads { for _ in 0..<20 { try await Task.sleep(nanoseconds: 20_000_000); measure.layoutSubtreeIfNeeded() } }
            let size = measure.fittingSize
            measure.rootView = AnyView(EmptyView()); measure.layoutSubtreeIfNeeded()
            let image = try await renderEvidence(themed, name: "\(name)-\(style == .dark ? "dark" : "light")", width: max(280, min(size.width, 1000)), height: max(120, min(size.height, 900)))
            let page = try await renderEvidence(color.environment(\.colorScheme, style.colorScheme).preferredColorScheme(style.colorScheme), name: "page", width: 20, height: 20)
            let expected = try XCTUnwrap(page.colorAt(x: 10, y: 10)), edge = try XCTUnwrap(image.colorAt(x: 3, y: image.pixelsHigh / 2))
            XCTAssertEqual(edge.greenComponent, expected.greenComponent, accuracy: 0.02, "\(name) \(style)", file: file, line: line)
        }
    }

    func testThread() async throws {
        let model = try await model()
        let root = try XCTUnwrap(model.posts.first { $0.id == 1 })
        await model.openThread(root)
        XCTAssertEqual(model.replies.map(\.id), [2, 3])
        try await draw("thread", NativeThreadView(model: model))
        try await draw("threads", NativeThreadsView(model: model))
    }

    private func settings(_ model: NativeChatPreviewModel, _ appearance: NativeAppearancePreferences? = nil) -> some View {
        NativeDesktopSettingsView(model: model, preferences: NativeDesktopPreferences(loginItem: LoginItem()), appearancePreferences: appearance)
    }

    func testSettings() async throws {
        let model = try await model()
        for category in NativeSettingsCategory.allCases {
            model.settingsCategory = category
            try await draw("settings-\(category.rawValue)", settings(model), edge: NativeChatColors.surface)
        }
        try await draw("shortcuts", NativeKeyboardShortcutsView())
    }

    func testAccountSettings() async throws {
        let model = try await model()
        try await draw("profile-editor", NativeProfileEditorView(model: model))
        try await draw("availability", NativeManualPresenceView(model: model))
    }

#if DEBUG
    /// The settings that come from the account, after they have loaded.
    func testLoadedAccountSettings() async throws {
        NativeNotificationSettingsFixture.reset()
        let model = try await NativeNotificationSettingsFixture.makeModel()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        for category in NativeSettingsCategory.allCases {
            model.settingsCategory = category
            try await draw("loaded-\(category.rawValue)", settings(model), loads: true, edge: NativeChatColors.surface)
        }
        model.settingsCategory = .appearance
        let account = NativeAppearancePreferences(); account.theme = .account
        try await draw("loaded-account-theme", settings(model, account), loads: true, edge: NativeChatColors.surface)
        try await draw("loaded-availability", NativeManualPresenceView(model: model), loads: true)
        try await draw("loaded-apps", NativeApplicationLauncherView(model: model), loads: true)
        try await draw("loaded-devices", NativePairedDevicesView(model: model), loads: true)
        try await draw("loaded-photo", NativeProfilePhotoEditor(model: model), loads: true)
    }
#endif

    func testConversationDialogs() async throws {
        let model = try await model(), channel = try XCTUnwrap(model.selectedChannel)
        try await draw("new-conversation", NativeNewConversationView(model: model))
        try await draw("new-channel", NativeCreateChannelView(model: model))
        try await draw("members", NativeConversationMembersView(model: model, channel: channel))
        try await draw("add-members", NativeAddMembersView(model: model, channel: channel, existing: []))
        try await draw("channel-details", NativeChannelDetailsView(model: model, channelID: 23))
        try await draw("channel-alerts", NativeChannelAlertsView(model: model, channelID: 23))
    }

    func testChannelActions() async throws {
        let model = try await model(), channel = try XCTUnwrap(model.selectedChannel)
        try await draw("channel-close", NativeChannelCloseView(model: model, channel: channel))
        try await draw("history-archive", NativeHistoryArchiveActionView(model: model, channelID: 23))
        try await draw("channel-browser", NativeChannelBrowserView(model: model))
        try await draw("hidden", NativeHiddenConversationsView(model: model))
        try await draw("bots", NativeBotBrowserView(model: model))
        try await draw("webhooks", NativeWebhooksView(model: model))
    }

    func testMessageDialogs() async throws {
        let model = try await model(), post = try XCTUnwrap(model.posts.first { $0.id == 4 })
        try await draw("reminder", NativeReminderEditor(model: model, post: post))
        try await draw("forward", NativeForwardMessageView(model: model, post: post))
        try await draw("read-status", NativeMessageReadStatusView(model: model, post: post, initialUnread: false))
        try await draw("poll", NativePollComposer(model: model, channelID: 23))
        try await draw("schedule", NativeScheduleComposer(model: model, channelID: 23))
        try await draw("snippet", NativeSnippetComposer(model: model, channelID: 23))
    }

    func testCollections() async throws {
        let model = try await model()
        try await draw("saved", NativeMessageCollection(model: model))
        try await draw("search", NativeMessageSearchView(model: model))
        try await draw("reminders", NativeRemindersView(model: model))
        try await draw("scheduled", NativeScheduledMessagesView(model: model, channelID: 23))
        try await draw("downloads", NativeDownloadsView(model: model))
        try await draw("guide", NativeFormattingGuide())
    }
}
