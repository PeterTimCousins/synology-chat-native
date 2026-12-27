import SwiftUI
import UserNotifications
import XCTest
@testable import SynologyChatNative

/// What people expect of any chat app: moving around by keyboard, reading without opening, and settings that keep themselves.
@MainActor final class NativeEverydayBehaviourTests: XCTestCase {
    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        return model
    }
    private func server(unread: [Int: Int] = [:]) -> SessionTestServer {
        let server = SessionTestServer()
        server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10])]
            + [23, 24, 25, 26].map { SessionTestServer.channel($0, more: ["unread": unread[$0] ?? 0]) }
        for id in [23, 24, 25, 26] { server.posts[id] = [SessionTestServer.post(id * 100, in: id)] }
        return server
    }

    func testKeysMoveThroughTheSidebarAndFindUnreadConversations() async throws {
        let model = try await connected(server(unread: [23: 2, 26: 1]))
        model.selectConversation(24)
        model.navigate(.nextConversation); XCTAssertEqual(model.selection, 25)
        model.navigate(.previousConversation); model.navigate(.previousConversation); XCTAssertEqual(model.selection, 23)
        model.selectConversation(24)
        XCTAssertEqual(model.neighbour(1, unread: true), 26)
        XCTAssertEqual(model.neighbour(-1, unread: true), 23)
        model.selectConversation(26)
        XCTAssertEqual(model.neighbour(1, unread: true), 23, "The search goes on at the other end")
        XCTAssertNil(model.neighbour(10, unread: false))
        let owner = UUID(); model.beginMessageEditing(owner: owner)
        XCTAssertFalse(model.canPerform(.nextConversation), "An open edit is not lost")
        model.endMessageEditing(owner: owner)
    }

    func testBackAndForwardFollowTheVisitsLikeABrowser() async throws {
        let model = try await connected(server())
        for id in [23, 24, 25] as [Int64] { model.selectConversation(id) }
        model.navigate(.back); XCTAssertEqual(model.selection, 24)
        model.navigate(.back); XCTAssertEqual(model.selection, 23)
        model.navigate(.forward); XCTAssertEqual(model.selection, 24)
        model.selectConversation(26)
        XCTAssertFalse(model.canPerform(.forward), "A new visit ends the way forward")
        model.navigate(.back); XCTAssertEqual(model.selection, 24)
        // A conversation that has gone is passed over.
        model.channels.removeAll { $0.id == 23 }
        model.navigate(.back); XCTAssertNotEqual(model.selection, 23)
        model.signOutLocally()
        XCTAssertEqual(model.visits, .init())
    }

    func testMarkingAsReadReportsTheNewestMessageWithoutOpeningTheConversation() async throws {
        let server = server(unread: [24: 3])
        server.posts[24] = [SessionTestServer.post(2402, in: 24), SessionTestServer.post(2401, in: 24)]
        var viewed: [[String: String]] = []
        server.respond = { call, fields in
            guard call == "SYNO.Chat.Channel.view" else { return nil }
            viewed.append(fields)
            server.channels = server.channels.map { $0["channel_id"] as? Int == 24 ? $0.merging(["unread": 0]) { $1 } : $0 }
            return [:]
        }
        let model = try await connected(server)
        model.selectConversation(23)
        XCTAssertTrue(model.canPerform(.markAllRead))
        await model.markRead([24])
        let reports = viewed.filter { $0["channel_id"] == "24" }
        XCTAssertEqual(reports.map { $0["last_view_at"] }, ["2402"])
        try await server.wait("read") { model.unreadConversations.isEmpty }
        XCTAssertEqual(model.selection, 23); XCTAssertFalse(model.canPerform(.markAllRead))
    }

    func testOnlyConversationsThatAreNotOpenShowADraft() async throws {
        let model = try await connected(server())
        model.selectConversation(23); model.draft = "Half a thought"
        func marked(_ id: Int64) -> Bool { model.channels.first { $0.id == id }.map(model.hasUnsentDraft) == true }
        XCTAssertFalse(marked(23))
        model.selectConversation(24)
        XCTAssertTrue(marked(23)); XCTAssertFalse(marked(24))
        model.drafts[23] = " \n"
        XCTAssertFalse(marked(23))
    }

    private func destination(_ model: NativeChatPreviewModel, channel: Int = 24, thread: String = "") throws -> ChatNotificationDestination {
        try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": try XCTUnwrap(model.notificationRouting.activeScope), "nativeChannelID": String(channel),
                                                             "nativePostID": "2400", "nativeThreadID": thread]))
    }

    func testAReplyFromANotificationIsSentWithoutLeavingTheOpenConversation() async throws {
        let server = server()
        var sent: [[String: String]] = []
        server.respond = { call, fields in
            guard call == "SYNO.Chat.Post.create" else { return nil }
            sent.append(fields)
            return SessionTestServer.post(2500, in: 24).merging(["message": "On my way"]) { $1 }
        }
        let model = try await connected(server)
        model.selectConversation(23); model.draft = "Something else"
        model.replyFromNotification(try destination(model), text: "On my way")
        try await server.wait("sent") { sent.count == 1 && !model.sending }
        XCTAssertEqual(sent.first?["channel_id"], "24")
        XCTAssertEqual(model.selection, 23); XCTAssertEqual(model.draft, "Something else"); XCTAssertNil(model.drafts[24])
        model.replyFromNotification(try destination(model), text: "  ")
        XCTAssertFalse(model.sending)
    }

    func testAReplyThatCannotBeSentStaysAsADraftInItsConversation() async throws {
        let server = server()
        let model = try await connected(server)
        model.selectConversation(23); await model.historyTask?.value
        server.respond = { call, _ in
            if call == "SYNO.Chat.Post.create" { server.refusal = 105 }
            return nil
        }
        model.replyFromNotification(try destination(model), text: "On my way")
        try await server.wait("returned") { model.drafts[24] == "On my way" && model.selection == 24 }
        // Loading the opened conversation clears `error`, so the reason is a notice.
        XCTAssertEqual(model.visibleNotices.last?.reply?.channelID, 24)
        // A reply that waited too long for the connection is not sent behind the writer's back.
        let before = server.calls.filter { $0 == "SYNO.Chat.Post.create" }.count
        model.selectConversation(23)
        model.replyFromNotification(try destination(model, channel: 25), text: "Late", at: Date().addingTimeInterval(-600))
        XCTAssertEqual(model.drafts[25], "Late")
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Post.create" }.count, before)
    }

    func testNotificationActionsDoOnlyWhatTheySay() throws {
        let notifications = NativeChatNotifications(submit: { _ in })
        var log: [String] = []
        notifications.onOpen = { _ in log.append("open") }
        notifications.onReply = { log.append("reply \($1)") }
        notifications.onMarkRead = { _ in log.append("read") }
        let info: [AnyHashable: Any] = ["nativeAccountScope": String(repeating: "a", count: 64), "nativeChannelID": "24", "nativePostID": "3"]
        for action in [UNNotificationDefaultActionIdentifier, UNNotificationDismissActionIdentifier, NativeChatNotifications.replyAction, NativeChatNotifications.readAction, "unknown"] {
            notifications.respond(action: action, text: "Hi", userInfo: info)
        }
        XCTAssertEqual(log, ["open", "reply Hi", "read"])
        XCTAssertEqual(NativeChatNotifications.categories().first?.actions.map(\.identifier), [NativeChatNotifications.replyAction, NativeChatNotifications.readAction])
    }

    func testThemeFollowsTheMacUnlessAnotherOneIsChosen() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: temporaryPreferences("NativeEverydayBehaviourTests.")))
        XCTAssertEqual(NativeAppearancePreferences(defaults: defaults).theme, .system)
        defaults.set(true, forKey: NativeAppearancePreferences.earlierKey)
        let preferences = NativeAppearancePreferences(defaults: defaults)
        XCTAssertEqual(preferences.theme, .account, "The choice made in an earlier version is kept")
        XCTAssertEqual(preferences.style(account: .light), .light); XCTAssertEqual(preferences.style(account: nil), .dark)
        preferences.theme = .light
        XCTAssertEqual(preferences.style(account: .dark), .light)
        XCTAssertEqual(NativeAppearancePreferences(defaults: defaults).theme, .light)
        XCTAssertEqual(NativeAppearancePreferences().theme, .dark)
    }

    func testDownloadsGoToTheFolderUnlessAsked() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: temporaryPreferences("NativeEverydayBehaviourTests.")))
        let preferences = ChatDownloadPreferences(defaults: defaults)
        XCTAssertFalse(preferences.asksWhereToSave)
        let usual = try XCTUnwrap(preferences.initialFolder)
        preferences.remember(destination: usual.appendingPathComponent("a.txt"))
        XCTAssertNil(preferences.lastFolder, "The usual folder is not a choice")
        preferences.remember(destination: URL(fileURLWithPath: "/tmp/elsewhere/a.txt"))
        XCTAssertEqual(preferences.lastFolder?.lastPathComponent, "elsewhere")
        preferences.asksWhereToSave = true
        XCTAssertTrue(ChatDownloadPreferences(defaults: defaults).asksWhereToSave)
    }

    // MARK: Settings that save themselves

    private struct Failure: LocalizedError { var errorDescription: String? { "No answer" } }
    private func settle(_ setting: NativeAccountSetting<Int, Int>) async { while setting.busy { await setting.task?.value; await Task.yield() } }

    func testAChangeIsSavedAtOnceAndLaterChangesFollow() async {
        var stored = 1, saves: [Int] = []
        let setting = NativeAccountSetting<Int, Int> { $0 }
        setting.start(load: { stored }, save: { _, new in await Task.yield(); saves.append(new); stored = new; return new })
        await settle(setting); XCTAssertEqual(setting.value, 1)
        setting.set(2); setting.set(3); setting.set(4)
        await settle(setting)
        XCTAssertEqual(saves, [2, 4], "Only the last choice made while saving matters")
        XCTAssertEqual(setting.value, 4); XCTAssertEqual(stored, 4); XCTAssertNil(setting.failure)
    }

    func testAFailedChangeShowsWhatTheServerHas() async {
        var stored = 1, lostAnswer = false
        let setting = NativeAccountSetting<Int, Int> { $0 }
        setting.start(load: { stored }, save: { _, new in if lostAnswer { stored = new }; throw Failure() })
        await settle(setting)
        setting.set(2); await settle(setting)
        XCTAssertEqual(setting.value, 1); XCTAssertEqual(setting.failure, "No answer")
        lostAnswer = true
        setting.set(2); await settle(setting)
        XCTAssertEqual(setting.value, 2); XCTAssertNil(setting.failure, "The change did arrive")
    }

    func testAnUnfinishedChoiceWaitsUntilItIsValid() async {
        var saves: [Int] = []
        let setting = NativeAccountSetting<Int, Int> { $0 }
        setting.start(load: { 1 }, save: { _, new in saves.append(new); return new }, accepts: { _, new in new > 0 })
        await settle(setting)
        setting.set(-5); XCTAssertFalse(setting.busy); XCTAssertEqual(setting.value, -5)
        setting.set(6); await settle(setting)
        XCTAssertEqual(saves, [6])
    }

    func testClosingSettingsStillFinishesTheChange() async {
        var saved = false
        let setting = NativeAccountSetting<Int, Int> { $0 }
        setting.start(load: { 1 }, save: { _, new in try await Task.sleep(nanoseconds: 20_000_000); saved = true; return new })
        await settle(setting)
        setting.set(2); setting.stop(); await settle(setting)
        XCTAssertTrue(saved)
    }
}
