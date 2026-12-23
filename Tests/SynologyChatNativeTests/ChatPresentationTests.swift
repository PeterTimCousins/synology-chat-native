import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

private func decoded<T: Decodable>(_ type: T.Type, _ value: [String: Any]) throws -> T {
    try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
}

/// Text and labels that need no connection.
@MainActor final class ChatPresentationTextTests: XCTestCase {
    private let names: [Int64: String] = [10: "Peter", 6: "Peer", 40: "Build Bot"]

    private func event(_ system: [String: Any]) throws -> ChatPost {
        try decoded(ChatPost.self, ["post_id": 10, "channel_id": 4, "creator_id": 1, "message": "", "type": "system", "create_at": 1500, "system_props": system])
    }
    private func text(_ system: [String: Any]) throws -> String { try event(system).systemEventText(names: names, language: .english) }
    private func user(_ values: [String: Any]) throws -> ChatUser {
        try decoded(ChatUser.self, ["user_id": 6, "nickname": "Peer", "username": "peer", "type": "human", "human_type": "dsm"].merging(values) { _, new in new })
    }

    func testCloseKickAndReviveNameTheConversationTheReasonAndThePerson() throws {
        let channel: [String: Any] = ["channel_id": 9, "name": "Launch", "type": "private"]
        XCTAssertEqual(try text(["event": "channel.kick", "extra": ["channel": channel]]), "You were removed from “Launch”.")
        XCTAssertEqual(try text(["event": "channel.revive", "trigger_user_id": 10, "extra": channel]), "Peter restored your access to “Launch”. You can open it again.")
        XCTAssertEqual(try text(["event": "channel.close", "trigger_user_id": 10, "extra": ["channel": channel, "reason": "user_trigger"]]),
                       "The channel “Launch” has been closed. Peter closed the channel.")
        XCTAssertEqual(try text(["event": "channel.close", "trigger_user_id": 6, "extra": ["channel": channel, "reason": "user_deleted"]]),
                       "The channel “Launch” has been closed. User Peer was deleted.")
        XCTAssertEqual(try text(["event": "channel.close", "extra": ["channel": channel, "reason": "admin_toggle"]]),
                       "The channel “Launch” has been closed. An administrator did this.")
        XCTAssertEqual(try text(["event": "channel.close", "extra": ["channel": channel, "reason": "future_reason"]]), "The channel “Launch” has been closed.")
    }

    func testFormerlyGenericEventsAreReadable() throws {
        XCTAssertEqual(try text(["event": "user.broken", "trigger_user_id": 10]), "Peter cannot open this channel until another member restores their access.")
        XCTAssertEqual(try text(["event": "user.forgot_password"]), "Your encryption key was reset.")
        XCTAssertEqual(try text(["event": "user.delete", "trigger_user_id": 10, "extra": ["nickname": "100% %@"]]), "Peter deleted the integration 100% %@.")
        XCTAssertEqual(try text(["event": "bot.set_disabled", "trigger_user_id": 10, "extra": ["nickname": "Build", "is_disabled": true]]), "Peter disabled the integration Build.")
        XCTAssertEqual(try text(["event": "bot.set_disabled", "trigger_user_id": 10, "extra": ["nickname": "Build", "is_disabled": false]]), "Peter enabled the integration Build.")
        XCTAssertEqual(try text(["event": "bot.reset", "target_user_ids": [40]]), "Build Bot has been reset.")
        XCTAssertTrue(try text(["event": "welcome.message", "trigger_user_id": 10]).hasPrefix("Hi Peter,\n"))
        XCTAssertNotEqual(try text(["event": "welcome.nativeapp"]), "Conversation event.")
        XCTAssertEqual(try text(["event": "future.event"]), "Conversation event.")
    }

    func testCommandResponseIsTheServerTextAndOnlyEncryptionNoticesOfferSetup() throws {
        XCTAssertEqual(try event(["event": "command.resp", "extra": "Usage: /x"]).system_props?.commandResponse, "Usage: /x")
        XCTAssertEqual(try text(["event": "command.resp", "extra": "Usage: /x"]), "Usage: /x")
        XCTAssertNil(try event(["event": "command.resp", "extra": ""]).system_props?.commandResponse)
        XCTAssertNil(try event(["event": "channel.join", "extra": "Usage"]).system_props?.commandResponse)
        XCTAssertEqual(try event(["event": "encrypt.notify"]).system_props?.offersEncryptionSetup, true)
        XCTAssertEqual(try event(["event": "encrypt.enabled"]).system_props?.offersEncryptionSetup, true)
        XCTAssertEqual(try event(["event": "encrypt.disabled"]).system_props?.offersEncryptionSetup, false)
    }

    func testPresenceIsUnknownForBotsDeactivatedPeopleAndUnexpectedValues() throws {
        XCTAssertEqual(try user(["status": "online"]).presence, .online)
        XCTAssertEqual(try user(["status": "offline"]).presence, .offline)
        XCTAssertNil(try user(["status": "busy"]).presence)
        XCTAssertNil(try user([:]).presence)
        XCTAssertNil(try user(["status": "online", "type": "bot"]).presence)
        XCTAssertNil(try user(["status": "online", "is_disabled": true]).presence)
    }

    func testAuthorLabelMarksBotsAndDeactivatedPeopleWithoutChangingNames() throws {
        XCTAssertEqual(ChatAuthorLabel.text("Peer", user: try user([:])), "Peer")
        XCTAssertEqual(ChatAuthorLabel.text("Build", user: try user(["type": "bot"])), "Build [Bot]")
        XCTAssertEqual(ChatAuthorLabel.text("Peer", user: try user(["is_disabled": true])), "Peer - Deactivated user")
        XCTAssertEqual(ChatAuthorLabel.text("User 9", user: nil), "User 9")
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
        model.directory = [try user(["type": "bot"]), try user(["user_id": 7, "deleted": true])]
        XCTAssertEqual(model.authorLabel(6), "Peer [Bot]")
        XCTAssertEqual(model.authorLabel(7), "Peer - Deactivated user")
        XCTAssertEqual(model.names[6], "Peer")
        XCTAssertEqual(model.names[7], "Peer")
    }

    func testBuiltInCommandTextNeverShowsAKeyAndCustomJitsiExplainsItsOptions() throws {
        func command(_ name: String, _ props: [String: Any], id: Int64) throws -> ChatUser {
            try user(["user_id": id, "type": "bot", "bot_type": "slash", "slash_props": props.merging(["cmd": name]) { old, _ in old }])
        }
        let users = [
            try command("jitsi", ["description": "webhook_builtin:desc_conference_jitsi", "usage": "webhook_builtin:usage"], id: 20),
            try command("appearin", ["description": "webhook_builtin:desc_conference_appearin"], id: 21),
            try command("jumpchat", ["description": "webhook_builtin:desc_conference_jumpchat"], id: 22),
            try command("other", ["description": "webhook_builtin:future", "usage": "/other [name]"], id: 23)
        ]
        let commands = Dictionary(uniqueKeysWithValues: try ChatSlashCommand.catalogue(users: users, encrypted: false).map { ($0.name, $0) })
        for command in commands.values { XCTAssertFalse((command.description + command.usage).contains("webhook_builtin")) }
        XCTAssertEqual(commands["appearin"]?.description, "Start an Appear.in video meeting")
        XCTAssertEqual(commands["jumpchat"]?.description, "Start a JumpChat video meeting")
        XCTAssertEqual(commands["jitsi"]?.usage, "/jitsi")
        XCTAssertNil(commands["jitsi"]?.argumentHint)
        XCTAssertEqual(commands["other"]?.argumentHint, "[name]")
        let custom = try ChatSlashCommand.catalogue(users: users, encrypted: false, customJitsi: true).first { $0.name == "jitsi" }
        XCTAssertEqual(custom?.argumentHint, "-s [1-5] [conference title]")
    }

    func testIntegratedAppTextUsesTheFallbackAndNeverAKey() throws {
        XCTAssertEqual(ChatIntegratedApp.readable("SYNO.App:app:title:Calendar: team"), "Calendar: team")
        XCTAssertNil(ChatIntegratedApp.readable("SYNO.App:app:title"))
        XCTAssertNil(ChatIntegratedApp.readable("SYNO.App:app:title:"))
        XCTAssertEqual(ChatIntegratedApp.readable("Plain title"), "Plain title")
        XCTAssertEqual(ChatIntegratedApp.readable("Note: open: at 10"), "Note: open: at 10")
        let app = try decoded(ChatIntegratedApp.self, ["app_id": "SYNO.App", "title": "SYNO.App:app:title", "desc": "SYNO.App:app:desc"])
        XCTAssertEqual(app.title, "SYNO.App")
        XCTAssertNil(app.desc)
        XCTAssertThrowsError(try decoded(ChatIntegratedApp.self, ["app_id": "", "title": "x"]))
    }

    func testMalformedWelcomeNoteKeepsTheBot() throws {
        XCTAssertEqual(try user(["chatbot_props": ["welcome_note": "  Ask me \n"]]).chatbot_props?.note, "Ask me")
        XCTAssertNil(try user(["chatbot_props": ["welcome_note": 4]]).chatbot_props?.note)
        XCTAssertNil(try user(["chatbot_props": "broken"]).chatbot_props?.note)
    }

    func testPollOptionLinksAreDistinctWebAddresses() {
        XCTAssertEqual(NativePollChoiceLinks.destinations("Hall https://a.example/x or https://a.example/x, https://b.example").map(\.absoluteString),
                       ["https://a.example/x", "https://b.example"])
        XCTAssertTrue(NativePollChoiceLinks.destinations("Friday").isEmpty)
    }

    func testIntroductionRowFollowsHistoryStartAndIsNeverAReadingAnchor() {
        var state = NativeTableTimelineState()
        let scope = NativeTableTimelineState.Scope(account: 1, channel: 2, token: UUID())
        state.replace(scope: scope, postIDs: [5, 6], older: true, newer: false, empty: false)
        XCTAssertEqual(state.rows, [.top, .older, .post(5), .post(6), .bottom])
        let generation = state.generation
        state.replace(scope: scope, postIDs: [4, 5, 6], older: false, newer: false, empty: false, introduction: true)
        XCTAssertEqual(state.rows, [.top, .introduction, .post(4), .post(5), .post(6), .bottom])
        XCTAssertNotEqual(state.generation, generation)
        XCTAssertNil(NativeTableTimelineState.Row.introduction.messageID)
        state.replace(scope: scope, postIDs: [], older: false, newer: false, empty: true, introduction: true)
        XCTAssertEqual(state.rows, [.top, .introduction, .empty, .bottom])
    }
}

/// Behaviour that depends on a connected account. Every request goes to a synthetic transport.
@MainActor final class ChatPresentationTests: XCTestCase {
    override func setUp() { super.setUp(); PresentationProtocol.reset() }

    private func model() async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PresentationProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: configuration))
        })
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://presentation-fixture.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                         username: "synthetic", importedFromOfficialApp: false))
        XCTAssertTrue(model.connected, model.error ?? "Not connected")
        model.suspendLiveForProbe(); model.liveStatus = .live; model.error = nil
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func open(_ id: Int64, in model: NativeChatPreviewModel) async throws -> ChatChannel {
        model.selection = id
        model.loadSelection()
        await model.historyTask?.value
        XCTAssertNil(model.error)
        // Sign-in does not wait for the member lists.
        for _ in 0..<500 where id == 93 && model.channelMemberIDs[93] == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        return try XCTUnwrap(model.selectedChannel)
    }

    func testPresenceAndDeactivationFollowTheLiveDirectory() async throws {
        let model = try await model()
        let channel = try await open(93, in: model)
        XCTAssertEqual(model.directPresence(channel), .online)
        XCTAssertEqual(model.sidebarLabel(channel), "Peer, online")
        XCTAssertEqual(model.headerTitle(channel), "Peer")
        PresentationProtocol.users[1]["status"] = "offline"
        try await model.refreshUserProfiles()
        XCTAssertEqual(model.sidebarLabel(channel), "Peer, offline")
        let choice = ChatMentionChoice.person(try XCTUnwrap(model.directoryUser(6)), inConversation: true)
        XCTAssertTrue(model.mentionLabel(choice).hasSuffix(", offline"))
        PresentationProtocol.users[1]["is_disabled"] = true
        try await model.refreshUserProfiles()
        XCTAssertNil(model.directPresence(channel))
        XCTAssertEqual(model.sidebarLabel(channel), "Peer, Deactivated user")
        XCTAssertEqual(model.headerTitle(channel), "Peer - Deactivated user")
        XCTAssertEqual(model.title(channel), "Peer")
        let encrypted = try decoded(ChatChannel.self, ["channel_id": 93, "name": "", "type": "anonymous", "encrypted": true, "unread": 0])
        XCTAssertNil(model.directPresence(encrypted))
    }

    func testIntroductionTextDependsOnTheConversationAndUpdatesWithTheBot() async throws {
        let model = try await model()
        func text(_ id: Int64) async throws -> String {
            guard case .text(let value) = model.introduction(try await open(id, in: model)) else { XCTFail("Expected text"); return "" }
            return value
        }
        let direct = try await text(93), bot = try await text(94), channel = try await text(95), general = try await text(1)
        XCTAssertEqual(direct, "This is a conversation between you and Peer.")
        XCTAssertEqual(bot, "Ask me <b>anything</b>")
        XCTAssertTrue(channel.hasPrefix("“Launch” is a private channel. People join by invitation. It was created on "), channel)
        XCTAssertFalse(general.contains("created"), general)
        PresentationProtocol.users[2]["chatbot_props"] = ["welcome_note": ""]
        try await model.refreshUserProfiles()
        let withoutURL = try await text(94)
        XCTAssertEqual(withoutURL, "This is a conversation between you and Helper.", "Nothing can be sent to a bot without an outgoing URL")
        PresentationProtocol.users[2]["has_url"] = true
        try await model.refreshUserProfiles()
        let updated = try await text(94)
        XCTAssertEqual(updated, "You can now send messages to this bot.")
        let space = try decoded(ChatChannel.self, ["channel_id": 96, "name": "", "type": "synobot", "encrypted": false, "unread": 0])
        guard case .tips(let tips) = model.introduction(space) else { return XCTFail("Expected tips") }
        XCTAssertEqual(tips.count, 5)
    }

    func testIntroductionWaitsForTheConfirmedStartOfHistory() async throws {
        // Alternating authors keep every row's own header, so row heights do not change with the row above.
        PresentationProtocol.posts = (100..<145).map { PresentationProtocol.post($0, ["creator_id": $0 % 2 == 0 ? 6 : 10]) }
        let model = try await model()
        XCTAssertFalse(model.isAtHistoryStart)
        _ = try await open(93, in: model)
        XCTAssertTrue(model.canLoadOlder)
        XCTAssertFalse(model.isAtHistoryStart)

        let view = NativeVirtualTimeline(model: model, onBottomChanged: { _ in }), coordinator = view.makeCoordinator()
        let scroll = view.makeTimelineView(coordinator: coordinator)
        let document = try XCTUnwrap(scroll.documentView as? NativeVirtualTimeline.Document)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 360), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        defer { coordinator.detach(); window.contentView = nil; window.close() }
        func settle() async {
            coordinator.update(NativeVirtualTimeline(model: model, onBottomChanged: { _ in }))
            for _ in 0..<12 {
                window.contentView?.layoutSubtreeIfNeeded()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            }
        }
        await settle()
        XCTAssertFalse(document.canonicalRows.contains(.introduction))
        // Read from the top of the loaded page, then load the final page above it.
        let first = try XCTUnwrap(document.canonicalRows.firstIndex(of: .post(115)))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.rect(ofRow: first).minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle()
        let anchor = try XCTUnwrap(document.canonicalRows.firstIndex(of: .post(116)))
        let offset = document.rect(ofRow: anchor).minY - scroll.documentVisibleRect.minY
        await model.loadOlder()
        XCTAssertTrue(model.isAtHistoryStart)
        await settle()
        XCTAssertEqual(Array(document.canonicalRows.prefix(3)), [.top, .introduction, .post(100)])
        let moved = try XCTUnwrap(document.canonicalRows.firstIndex(of: .post(116)))
        XCTAssertEqual(document.rect(ofRow: moved).minY - scroll.documentVisibleRect.minY, offset, accuracy: 1)

        model.selection = nil
        XCTAssertFalse(model.isAtHistoryStart)
    }

    func testEmptyConversationShowsTheIntroductionOffscreen() async throws {
        let model = try await model()
        _ = try await open(94, in: model)
        XCTAssertTrue(model.isAtHistoryStart)
        let image = try await renderEvidence(VStack(alignment: .leading, spacing: 20) {
            NativeConversationIntroduction(model: model)
            NativeUserAvatar(avatars: model.avatars, user: model.directoryUser(6), name: "Peer", size: 34, presence: .online)
            NativeUserAvatar(avatars: model.avatars, user: model.directoryUser(6), name: "Peer", size: 24, presence: .offline)
        }.padding(20).frame(width: 520, height: 260, alignment: .topLeading).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text),
            name: "presentation-introduction", width: 520, height: 260)
        var colours = Set<NSColor>()
        for x in stride(from: 0, to: image.pixelsWide, by: 6) { for y in stride(from: 0, to: image.pixelsHigh, by: 6) { image.colorAt(x: x, y: y).map { _ = colours.insert($0) } } }
        XCTAssertGreaterThan(colours.count, 4)
    }

    func testPollOptionLinkIsLimitedToAddressesInThatOption() async throws {
        PresentationProtocol.posts = [PresentationProtocol.post(100, ["type": "vote", "message": "Where?", "props": ["vote": PresentationProtocol.poll]])]
        let model = try await model()
        _ = try await open(93, in: model)
        let post = try XCTUnwrap(model.posts.first), venue = URL(string: "https://venue.example/map")!
        XCTAssertNoThrow(try model.messageLinkIntent(post, destination: venue, source: .pollOption("Hall https://venue.example/map")))
        XCTAssertThrowsError(try model.messageLinkIntent(post, destination: venue, source: .pollOption("Park")))
        XCTAssertThrowsError(try model.messageLinkIntent(post, destination: URL(string: "https://other.example")!, source: .pollOption("Hall https://venue.example/map")))
        XCTAssertThrowsError(try model.messageLinkIntent(post, destination: venue, source: .pollOption("Hall https://venue.example/map and more")))
    }

    func testCommandResponseLinksOpenThroughTheNormalCheck() async throws {
        let response = "Read https://help.example/x"
        PresentationProtocol.posts = [PresentationProtocol.post(100, ["type": "system", "message": "", "system_props": ["event": "command.resp", "extra": response]])]
        let model = try await model()
        _ = try await open(93, in: model)
        let post = try XCTUnwrap(model.posts.first), help = URL(string: "https://help.example/x")!
        XCTAssertNoThrow(try model.messageLinkIntent(post, destination: help, source: .botText(response)))
        XCTAssertThrowsError(try model.messageLinkIntent(post, destination: help, source: .botText("Read https://help.example/x now")))
        XCTAssertThrowsError(try model.messageLinkIntent(post, destination: help, source: .body))
    }

    func testEncryptionSetupIsOfferedOnlyWhileTheServerAllowsIt() async throws {
        let model = try await model()
        let notice = try decoded(ChatPost.self, PresentationProtocol.post(100, ["type": "system", "message": "", "system_props": ["event": "encrypt.notify", "trigger_user_id": 6]]))
        XCTAssertTrue(model.offersEncryptionSetup(notice))
        XCTAssertTrue(model.canSetUpEncryptionFromNotice)
        var requests = 0
        let observation = model.encryptionSetupRequests.sink { requests += 1 }
        defer { observation.cancel() }
        model.requestEncryptionSetup()
        XCTAssertEqual(requests, 1)
        model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["allow_encryption": .bool(false)])))
        XCTAssertFalse(model.offersEncryptionSetup(notice))
        model.signOutLocally()
        XCTAssertFalse(model.canSetUpEncryptionFromNotice)
        model.requestEncryptionSetup()
        XCTAssertEqual(requests, 1)
    }

    func testIntegratedAppsAreListedAndAFailureStaysQuiet() async throws {
        let model = try await model()
        let apps = await model.loadIntegratedApps()
        XCTAssertEqual(apps.map(\.title), ["Calendar"])
        XCTAssertEqual(PresentationProtocol.appCalls.map { $0["version"] }, ["2"])
        let icon = await model.integratedAppIcon(try XCTUnwrap(apps.first))
        XCTAssertNil(icon, "A response that is not an image must not be accepted")
        XCTAssertEqual(PresentationProtocol.appCalls.last?["type"], "\"S\"")
        PresentationProtocol.appsFail = true
        let failed = await model.loadIntegratedApps()
        XCTAssertTrue(failed.isEmpty)
        XCTAssertNil(model.error)
    }

    // MARK: Archives

    private func archive(encrypted: Bool = false, reason: String = "leave_channel") throws -> ChatArchive {
        var channel: [String: Any] = ["channel_id": 70, "name": "Old", "type": "private", "encrypted": encrypted, "unread": 0]
        if encrypted { channel["channel_key_enc"] = "synthetic" }
        return try decoded(ChatArchive.self, ["archive_id": 6, "post_start": 0, "post_end": 5000, "post_id_start": 1, "post_id_end": 500,
                                              "props": ["channel": channel, "reason": reason, "trigger_user_id": 0]])
    }
    private func archivedPost(_ values: [String: Any] = [:]) throws -> ChatPost {
        try decoded(ChatPost.self, PresentationProtocol.post(100, ["channel_id": 70].merging(values) { _, new in new }))
    }

    func testArchivedMessageLinksOpenOnlyWhenShownAndConfirmWhenFlagged() async throws {
        let model = try await model(), source = try archive()
        let body = URL(string: "https://body.example/a")!, card = URL(string: "https://card.example")!, action = URL(string: "https://bot.example")!, venue = URL(string: "https://venue.example/map")!
        let post = try archivedPost(["message": "See https://body.example/a", "type": "vote", "url_props": [["url": "https://card.example", "title": "Card"]],
                                     "props": ["attachments": [["text": "Go to https://bot.example"]], "vote": PresentationProtocol.poll]])
        XCTAssertEqual(source.reasonTitle, "User left channel")
        for url in [body, action, venue] {
            let review = try XCTUnwrap(model.archiveLinkReview(post, archive: source, destination: url), url.absoluteString)
            XCTAssertFalse(review.requiresConfirmation)
            var opened: URL?
            XCTAssertTrue(model.openArchiveLink(review) { opened = $0; return true })
            XCTAssertEqual(opened, url)
        }
        XCTAssertEqual(model.archiveLinkReview(post, archive: source, destination: card) != nil, !model.hidesLinkPreviews)
        XCTAssertNil(model.archiveLinkReview(post, archive: source, destination: URL(string: "https://other.example")!))
        XCTAssertNil(model.archiveLinkReview(try archivedPost(["message": "See https://body.example/a", "channel_id": 71]), archive: source, destination: body))
        XCTAssertNil(model.archiveLinkReview(post, archive: try archive(encrypted: true), destination: body), "A locked archive must not open links")

        let flagged = try XCTUnwrap(model.archiveLinkReview(try archivedPost(["message": "See https://body.example/a", "props": ["safe_url": false]]), archive: source, destination: body))
        XCTAssertTrue(flagged.requiresConfirmation && flagged.flaggedByServer)
        model.signOutLocally()
        XCTAssertFalse(model.openArchiveLink(flagged) { _ in XCTFail("Opened after sign-out"); return true })
    }

    func testAFileOnAnArchivedPollOpensUnlessThePollWasDeleted() async throws {
        let model = try await model(), source = try archive()
        let file: [String: Any] = ["name": "Venue.pdf", "size": 12, "is_image": false]
        let poll = try archivedPost(["type": "vote", "file_props": file, "props": ["vote": PresentationProtocol.poll]])
        XCTAssertTrue(model.canOpenArchiveAttachment(poll, archive: source))
        XCTAssertEqual(model.archiveFilename(poll, archive: source), "Venue.pdf")
        XCTAssertTrue(model.canOpenArchiveAttachment(try archivedPost(["type": "file", "file_props": file]), archive: source))
        XCTAssertFalse(model.canOpenArchiveAttachment(try archivedPost(["type": "vote", "props": ["vote": PresentationProtocol.poll]]), archive: source))
        XCTAssertFalse(model.canOpenArchiveAttachment(try archivedPost(["type": "vote", "file_props": file, "props": ["vote": ["state": "delete"]]]), archive: source))
        XCTAssertFalse(model.canOpenArchiveAttachment(try archivedPost(["type": "sticker", "file_props": file]), archive: source))
        XCTAssertFalse(model.canOpenArchiveAttachment(poll, archive: try archive(encrypted: true)), "A locked archive must not open files")
    }

    func testArchivedLinkCardLoadsItsStoredPictureOnlyWhileTheCardIsShown() async throws {
        let model = try await model(), source = try archive()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        PresentationProtocol.image = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        func post(_ id: Int, image: String = "https://card.example/a.png") throws -> ChatPost {
            try archivedPost(["post_id": id, "message": "See https://card.example", "url_props": [["url": "https://card.example", "title": "Card", "image": image]]])
        }
        let shown = try post(100), preview = try XCTUnwrap(model.archiveLinkCards(shown, archive: source).first?.preview)
        let first = await model.archiveLinkImage(shown, archive: source, preview: preview)
        XCTAssertNotNil(first)
        XCTAssertEqual(PresentationProtocol.imageCalls.map { $0["post_id"] }, ["100"])
        let again = await model.archiveLinkImage(shown, archive: source, preview: preview)
        XCTAssertNotNil(again)
        XCTAssertEqual(PresentationProtocol.imageCalls.count, 1, "The picture is kept while the app runs")

        let other = try post(101, image: "https://card.example/b.png")
        let mismatched = await model.archiveLinkImage(other, archive: source, preview: preview)
        XCTAssertNil(mismatched, "Only a picture that belongs to this message may be requested")
        let locked = await model.archiveLinkImage(other, archive: try archive(encrypted: true), preview: preview)
        XCTAssertNil(locked)
        XCTAssertEqual(PresentationProtocol.imageCalls.count, 1)

        PresentationProtocol.imageType = "text/html"
        let refused = await model.archiveLinkImage(other, archive: source, preview: try XCTUnwrap(model.archiveLinkCards(other, archive: source).first?.preview))
        XCTAssertNil(refused)
        XCTAssertNil(model.error)
        model.signOutLocally()
        let signedOut = await model.archiveLinkImage(shown, archive: source, preview: preview)
        XCTAssertNil(signedOut)
    }

    func testArchivedSpecialPostsRenderAndDeletedPollsHideTheirChoices() async throws {
        let model = try await model(), source = try archive()
        XCTAssertEqual(ChatArchivedMessage.stickerName(try archivedPost(["type": "sticker"]), text: " :synthetic_01: "), "synthetic_01")
        XCTAssertNil(ChatArchivedMessage.stickerName(try archivedPost(), text: ":synthetic_01:"))
        let deleted = try archivedPost(["type": "vote", "message": "Where?", "props": ["vote": ["state": "delete"]]])
        XCTAssertTrue(deleted.isDeletedPoll)
        XCTAssertNil(ChatChannelPreviewContent.poll(deleted))
        let post = try archivedPost(["type": "vote", "message": "Where do we meet?", "reactions": [["sticker_name": "+1", "user_ids": [6, 10]]],
                                     "hashtags_additional": [["hashtag": "venue", "user_id": 6]],
                                     "props": ["vote": PresentationProtocol.poll, "attachments": [["text": "From the bot", "actions": [["type": "button", "text": "Approve", "name": "a", "value": "1"]]]]]])
        let host = NSHostingView(rootView: AnyView(NativeArchivedMessageContent(post: post, archive: source, model: model).padding(16)
            .frame(width: 560, height: 460, alignment: .topLeading).background(NativeChatColors.surface).environment(\.accessibilityEnabled, true)))
        _ = try await renderEvidence(NativeArchivedMessageContent(post: post, archive: source, model: model).padding(16)
            .frame(width: 560, height: 460, alignment: .topLeading).background(NativeChatColors.surface).foregroundColor(NativeChatColors.text),
            name: "presentation-archived-poll", width: 560, height: 460)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 560, height: 460), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 100_000_000)
        var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>(), spoken: [String] = [], disabledApprove = false
        while let node = pending.popLast() {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            let value: Any? = node.accessibilityValue?()
            let texts = [node.accessibilityLabel?(), node.accessibilityTitle?(), value as? String].compactMap { $0 ?? nil }
            spoken += texts
            if texts.contains("Approve"), node.isAccessibilityEnabled?() == false { disabledApprove = true }
            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        let all = spoken.joined(separator: "\n")
        for expected in ["Where do we meet?", "Park", "From the bot", "#venue", "Peer, Synthetic", "Open website: https://venue.example/map"] {
            XCTAssertTrue(all.contains(expected), "Missing \(expected) in:\n\(all)")
        }
        XCTAssertTrue(disabledApprove, "Actions in an archive must be disabled:\n\(all)")
    }
}

private final class PresentationProtocol: URLProtocol {
    static var users: [[String: Any]] = [], posts: [[String: Any]] = [], appCalls: [[String: String]] = [], appsFail = false
    static var imageCalls: [[String: String]] = [], imageType = "image/png", image = Data()
    static let poll: [String: Any] = [
        "state": "close", "options": ["multiple": false, "anonymous": false, "add_option": false, "expire_at": 0],
        "choices": [["id": "a", "text": "Hall https://venue.example/map", "count": 1, "voters": [6]], ["id": "b", "text": "Park", "count": 0, "voters": []]]
    ]
    static func post(_ id: Int64, _ values: [String: Any] = [:]) -> [String: Any] {
        ["post_id": id, "channel_id": 93, "creator_id": 6, "message": "Synthetic message \(id)", "type": "normal", "create_at": 1000 + id].merging(values) { _, new in new }
    }
    static func reset() {
        users = [["user_id": 10, "username": "synthetic", "nickname": "Synthetic", "type": "human", "human_type": "dsm", "status": "online"],
                 ["user_id": 6, "username": "peer", "nickname": "Peer", "type": "human", "human_type": "dsm", "status": "online"],
                 ["user_id": 40, "nickname": "Helper", "type": "bot", "bot_type": "chatbot", "chatbot_props": ["welcome_note": "Ask me <b>anything</b>"]]]
        posts = []; appCalls = []; appsFail = false; imageCalls = []; imageType = "image/png"; image = Data()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let api = request.url!.lastPathComponent
        if api == "SYNO.API.Info" {
            let names = ["SYNO.Chat.Post", "SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Channel.Member", "SYNO.Chat.Misc", "SYNO.Chat.Admin.Setting", "SYNO.Chat.App", "SYNO.Chat.Post.File"]
            return finish(["success": true, "data": Dictionary(uniqueKeysWithValues: names.map { ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 8, "requestFormat": "JSON"] as [String: Any]) })])
        }
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(contentsOf: buffer.prefix(count)) }
        }
        var query = URLComponents(); query.percentEncodedQuery = String(decoding: bytes, as: UTF8.self)
        let fields = Dictionary((query.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        let channelID = Int64(fields["channel_id"] ?? "") ?? 0
        func channel(_ id: Int64, _ name: String, _ type: String, _ values: [String: Any] = [:]) -> [String: Any] {
            ["channel_id": id, "name": name, "type": type, "encrypted": false, "unread": 0].merging(values) { _, new in new }
        }
        switch (api, fields["method"] ?? "") {
        case ("SYNO.Chat.User", "list"): finish(["success": true, "data": ["users": Self.users]])
        case ("SYNO.Chat.Channel", "list"):
            finish(["success": true, "data": ["channels": [channel(93, "", "anonymous"), channel(94, "", "chatbot", ["creator_id": 40]),
                channel(95, "Launch", "private", ["create_at": 1_700_000_000_000]), channel(1, "", "public", ["create_at": 1_700_000_000_000])]]])
        case ("SYNO.Chat.Channel.Member", "get"): finish(["success": true, "data": ["user_ids": channelID == 94 ? [10] : [10, 6]]])
        case ("SYNO.Chat.Misc", _): finish(["success": true, "data": ["acls": []]])
        case ("SYNO.Chat.Admin.Setting", _): finish(["success": true, "data": ["hide_post_url_preview": false, "file_size_limit": 0]])
        case ("SYNO.Chat.Post", "list"):
            let before = Int64(fields["post_id"] ?? "") ?? .max, count = Int(fields["prev_count"] ?? "") ?? 30
            let rows = channelID == 93 ? Self.posts.filter { ($0["post_id"] as? Int64 ?? 0) <= before } : []
            finish(["success": true, "data": ["posts": Array(rows.suffix(before == .max ? count : count + 1))]])
        case ("SYNO.Chat.Post.File", "og"):
            Self.imageCalls.append(fields)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": Self.imageType])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.image); client?.urlProtocolDidFinishLoading(self)
        case ("SYNO.Chat.App", let method):
            Self.appCalls.append(fields)
            if Self.appsFail || method == "icon" { finish(["success": false, "error": ["code": 400]]) }
            else { finish(["success": true, "data": ["apps": [["app_id": "SYNO.Cal", "title": "SYNO.Cal:app:title:Calendar", "desc": "SYNO.Cal:app:desc:Events"]]]]) }
        default: finish(["success": false, "error": ["code": 400]])
        }
    }
    private func finish(_ object: [String: Any]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: object)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
