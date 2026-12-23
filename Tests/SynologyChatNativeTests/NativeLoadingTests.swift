import SwiftUI
import XCTest
@testable import SynologyChatNative

private let memberRead = "SYNO.Chat.Channel.Member.get"

/// Signing in, refreshing and choosing a conversation must not wait for a request per conversation.
@MainActor final class NativeLoadingTests: XCTestCase {
    private var server: LoadingTestServer!

    private func model(_ configure: (NativeChatPreviewModel) -> Void = { _ in }) async -> NativeChatPreviewModel {
        let model = server.model()
        configure(model)
        addTeardownBlock { @MainActor in model.signOutLocally(); LoadingTestProtocol.server = nil }
        await server.connect(model)
        return model
    }
    private func title(_ id: Int64, in model: NativeChatPreviewModel) -> String? { model.channels.first { $0.id == id }.map(model.title) }
    private func event(_ name: String, _ json: [String: Any], in model: NativeChatPreviewModel) {
        let payload = try! JSONDecoder().decode(ChatJSON.self, from: JSONSerialization.data(withJSONObject: json))
        model.handleLiveEvent(.init(name: name, payload: payload))
    }
    override func setUp() async throws { server = LoadingTestServer() }

    func testListedMembersNameEveryConversationWithoutAMemberRead() async throws {
        server.addConversations(40, listed: true)
        let model = await model()
        XCTAssertTrue(model.connected, model.error ?? "")
        XCTAssertEqual(title(1003, in: model), "Person 103")
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.memberReads, [])
        // A change made elsewhere arrives with the refreshed list.
        server.channels[1] = LoadingTestServer.channel(1000, more: ["total_member_count": 3, "members": [10, 100, 101]])
        event("client.channel.join", ["channel_id": 1000], in: model)
        try await server.wait("new member") { title(1000, in: model) == "Person 100, Person 101" }
        XCTAssertEqual(server.memberReads, [])
    }

    func testTheConversationListIsShownWhileMembersAreStillBeingRead() async throws {
        server.addConversations(12, listed: false)
        server.override = { name, _ in name == memberRead ? .held : nil }
        let model = await model()
        XCTAssertTrue(model.connected)
        XCTAssertEqual(model.channels.count, 13)
        XCTAssertEqual(title(1000, in: model), "Conversation 1000")
        try await server.wait("first reads") { server.held.count == NativeMemberReads.limit }
        XCTAssertEqual(server.held.map(\.fields["channel_id"]).compactMap { $0 }.sorted(), ["1000", "1001", "1002", "1003"], "The most recent conversations come first")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.held.count, NativeMemberReads.limit, "Only a few reads run at once")
        server.override = nil
        server.releaseHeld()
        try await server.wait("names") { (1000..<1012).allSatisfy { title($0, in: model) == "Person \($0 - 900)" } }
    }

    func testMembersReadWhileSigningInAreNotReadAgainByTheFirstLiveRefresh() async throws {
        server.addConversations(8, listed: false)
        let model = await model()
        try await server.wait("names") { model.channelMemberIDs.count == 8 }
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertLessThan(server.memberReads.count, 16)
        let before = server.memberReads.count
        model.resyncAfterConnection()
        try await server.wait("a later reconnect reads all of them") { server.memberReads.count >= before + 8 }
    }

    func testTheFirstLiveRefreshLetsMembersThatAreStillBeingReadFinish() async throws {
        server.addConversations(8, listed: false)
        server.override = { name, _ in name == memberRead ? .held : nil }
        let model = await model()
        try await server.wait("first reads") { server.held.count == NativeMemberReads.limit }
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.memberReads.count, NativeMemberReads.limit, "Nothing is asked twice")
        server.override = nil
        server.releaseHeld()
        try await server.wait("names") { (1000..<1008).allSatisfy { title($0, in: model) == "Person \($0 - 900)" } }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.memberReads.count, 8)
    }

    func testOneRefusedConversationAffectsOnlyItsOwnRow() async throws {
        server.addConversations(6, listed: false)
        server.override = { name, fields in name == memberRead && fields["channel_id"] == "1001" ? .refused(117) : nil }
        let model = await model()
        try await server.wait("other names") { model.channelMemberIDs.count == 5 }
        XCTAssertEqual(title(1001, in: model), "Conversation 1001 (members unavailable)")
        XCTAssertNil(model.channelMemberIDs[1001], "Unknown members are not an empty list")
        XCTAssertEqual(title(1005, in: model), "Person 105")
    }

    func testAnExpiredSessionFoundLaterIsReportedAndStopsTheReads() async throws {
        server.addConversations(30, listed: false)
        server.override = { name, _ in name == memberRead ? .refused(106) : nil }
        let model = await model()
        try await server.wait("notice") { model.sessionNotices.contains { $0.kind == .access } }
        XCTAssertEqual(model.sessionNotices.first { $0.kind == .access }?.text, ChatAPIError.server(106).localizedDescription)
        XCTAssertLessThan(server.memberReads.count, 30)
    }

    func testAccountPeopleAndConversationFailuresStillFailSigningIn() async throws {
        server.addConversations(2, listed: true)
        for read in ["SYNO.Chat.User.list", "SYNO.Chat.Channel.list"] {
            for reply in [LoadingTestServer.Reply.lost, .refused(106), .refused(119)] {
                server.override = { name, _ in name == read ? reply : nil }
                let model = await model()
                XCTAssertFalse(model.connected, "\(read) \(reply)")
                XCTAssertNotNil(model.error)
                XCTAssertTrue(model.channels.isEmpty)
            }
        }
    }

    func testALostConnectionDuringARefreshKeepsNamesAndTriesAgain() async throws {
        server.addConversations(20, listed: false)
        let model = await model { $0.memberReadRetryDelays = [0.4] }
        try await server.wait("names") { model.channelMemberIDs.count == 20 }
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        let names = Dictionary(uniqueKeysWithValues: model.channels.map { ($0.id, model.title($0)) }), members = model.channelMemberIDs
        let before = server.memberReads.count
        server.override = { name, _ in name == memberRead ? .lost : nil }
        model.resyncAfterConnection()
        try await server.wait("failed reads") { server.memberReads.count > before }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertLessThanOrEqual(server.memberReads.count - before, NativeMemberReads.limit * 2, "The other reads would fail as well")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: model.channels.map { ($0.id, model.title($0)) }), names)
        XCTAssertEqual(model.channelMemberIDs, members)
        // The next attempt also finds what changed in the meantime.
        server.members[1004] = [10, 104, 105]
        server.override = nil
        try await server.wait("another attempt") { title(1004, in: model) == "Person 104, Person 105" }
    }

    func testAListThatContradictsTheServerIsNotUsedAgain() async throws {
        server.addConversations(3, listed: true)
        // The server's own answer names someone else than the list does.
        server.members[1000] = [10, 150]; server.members[1001] = [10, 151]
        let model = await model()
        XCTAssertEqual(title(1000, in: model), "Person 100")
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        _ = try await model.conversationMembers(channelID: 1000)
        try await server.wait("direct reads") { title(1000, in: model) == "Person 150" && title(1001, in: model) == "Person 151" }
        event("client.channel.update", ["channel_id": 1000], in: model)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(title(1000, in: model), "Person 150")
    }

    // MARK: Choosing a conversation

    func testTheSwitcherReadsNoMembersAndOpeningChecksOnlyTheChosenConversation() async throws {
        server.addConversations(40, listed: true)
        let model = await model()
        let preview = try XCTUnwrap(model.quickSwitchPreview())
        XCTAssertEqual(preview.entries.filter { $0.channel?.type == "anonymous" }.count, 40)
        let snapshot = try await model.loadQuickSwitcher()
        XCTAssertEqual(server.memberReads, [])
        XCTAssertEqual(Set(snapshot.entries.map(\.id)), Set(preview.entries.map(\.id)))
        let entry = try XCTUnwrap(snapshot.entries.first { $0.channel?.id == 1007 })
        // Other conversations no longer matter.
        server.override = { name, fields in name == memberRead && fields["channel_id"] != "1007" ? .lost : nil }
        let opened = try await model.openQuickSwitch(entry, snapshot: snapshot)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.selection, 1007)
        XCTAssertEqual(server.memberReads, [1007])
    }

    func testTheSwitcherShowsKnownDestinationsWhileTheServerIsStillAsked() async throws {
        server.addConversations(12, listed: true)
        server.channels[2]["unread"] = 3
        let model = await model()
        try await server.wait("live") { model.liveStatus == .live }
        try await Task.sleep(nanoseconds: 300_000_000)
        server.override = { name, _ in name == "SYNO.Chat.User.list" ? .held : nil }
        let image = try await renderEvidence(NativeQuickSwitcherView(model: model), name: "switcher-while-loading", width: 650, height: 560)
        XCTAssertFalse(server.held.isEmpty, "The refresh is still waiting")
        // The rows carry avatars and names; an empty list is one flat colour.
        var colours = Set<String>()
        for y in stride(from: 380, to: 900, by: 6) { for x in stride(from: 60, to: 700, by: 6) { colours.insert(image.colorAt(x: x, y: y)?.description ?? "") } }
        XCTAssertGreaterThan(colours.count, 8)
    }

    func testTheSwitcherLeavesOutAConversationWithUnknownMembers() async throws {
        server.addConversations(3, listed: false)
        server.override = { name, fields in name == memberRead && fields["channel_id"] == "1001" ? .refused(117) : nil }
        let model = await model()
        try await server.wait("names") { model.channelMemberIDs.count == 2 }
        let snapshot = try await model.loadQuickSwitcher()
        XCTAssertEqual(Set(snapshot.entries.compactMap { $0.channel?.id }), [23, 1000, 1002])
    }

    func testTheSwitcherReadsConversationsThatAreStillUnnamed() async throws {
        server.addConversations(6, listed: false)
        server.override = { name, _ in name == memberRead ? .lost : nil }
        let model = await model { $0.memberReadRetryDelays = [3600] }
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(model.channelMemberIDs.isEmpty)
        let preview = try XCTUnwrap(model.quickSwitchPreview()), partial = try await model.loadQuickSwitcher()
        XCTAssertTrue(partial.isIncomplete, "A lost connection keeps the rest of the list and says so")
        XCTAssertEqual(partial.entries.compactMap { $0.channel?.id }, [23])

        server.override = nil
        let snapshot = try await model.loadQuickSwitcher()
        XCTAssertFalse(snapshot.isIncomplete)
        XCTAssertEqual(Set(snapshot.entries.compactMap { $0.channel?.id }), Set([23] + (1000..<1006)))
        XCTAssertEqual(title(1003, in: model), "Person 103", "The sidebar uses what was read")
        // A person who was chosen from the earlier list stays chosen as the conversation with them.
        let person = try XCTUnwrap((preview.entries + partial.entries).first { $0.channel == nil && $0.person?.user_id == 103 } )
        XCTAssertEqual(snapshot.current(person)?.channel?.id, 1003)
        let conversation = try XCTUnwrap(snapshot.entries.first { $0.channel?.id == 1003 })
        XCTAssertNil(partial.current(conversation).flatMap(\.channel), "Never another conversation")
    }

    func testAFailedRefreshAfterReconnectingIsRepeatedUntilNamesAreRead() async throws {
        server.addConversations(3, listed: false)
        server.override = { name, _ in name == memberRead ? .lost : nil }
        let model = await model { $0.memberReadRetryDelays = [0.3] }
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        server.override = { name, _ in name == "SYNO.Chat.Channel.list" ? .lost : nil }
        let before = server.count("SYNO.Chat.Channel.list")
        model.resyncAfterConnection()
        try await server.wait("failed refresh") { server.count("SYNO.Chat.Channel.list") > before }
        XCTAssertTrue(model.channelMemberIDs.isEmpty)
        server.override = nil
        try await server.wait("names") { title(1002, in: model) == "Person 102" }
    }

    func testThreadsCanReadMembersWhileAnEarlierReadWaitsForItsNextAttempt() async throws {
        server.addConversations(1, listed: false)
        server.override = { name, _ in name == memberRead ? .lost : nil }
        let model = await model { $0.memberReadRetryDelays = [3600] }
        try await server.wait("live refresh") { model.liveStatus == .live && server.count("SYNO.Chat.Channel.list") >= 2 }
        try await Task.sleep(nanoseconds: 400_000_000)
        let channel = try XCTUnwrap(model.channels.first { $0.id == 1000 }), failed = server.memberReads.count
        model.readThreadMembersForTesting(channel)
        try await server.wait("a read that also fails") { server.memberReads.count == failed + 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        server.override = nil
        model.readThreadMembersForTesting(channel)
        try await server.wait("members") { model.channelMemberIDs[1000] == [10, 100] }
    }

    func testANotificationNamesTheSenderBeforeTheMembersAreKnown() async throws {
        server.addConversations(2, listed: false)
        server.channels[2]["total_member_count"] = 5
        server.override = { name, _ in name == memberRead ? .lost : nil }
        let model = await model { $0.memberReadRetryDelays = [3600] }
        let direct = try XCTUnwrap(model.channels.first { $0.id == 1000 }), group = try XCTUnwrap(model.channels.first { $0.id == 1001 })
        XCTAssertEqual(model.notificationTitle(direct, sender: 100).text, "Person 100")
        XCTAssertTrue(model.notificationTitle(direct, sender: 100).namesSender)
        XCTAssertEqual(model.notificationTitle(group, sender: 101).text, "Group conversation", "A group must not look like a private message")
        XCTAssertFalse(model.notificationTitle(group, sender: 101).namesSender)
        XCTAssertEqual(model.notificationTitle(direct, sender: nil).text, "Synology Chat")
    }

    func testStartingWithSomeoneFindsTheirExistingConversationInsteadOfCreatingAnother() async throws {
        server.addConversations(3, listed: false)
        server.override = { name, fields in name == memberRead && fields["channel_id"] == "1001" ? .refused(117) : nil }
        let model = await model()
        try await server.wait("names") { model.channelMemberIDs.count == 2 && model.liveStatus == .live }
        let snapshot = try await model.loadQuickSwitcher()
        let person = try XCTUnwrap(snapshot.entries.first { $0.channel == nil && $0.person?.user_id == 101 })
        // An unreadable conversation may be the one with this person, so nothing may be created.
        do { _ = try await model.openQuickSwitch(person, snapshot: snapshot); XCTFail("Must not start") } catch { }
        server.override = nil
        let opened = try await model.openQuickSwitch(person, snapshot: snapshot)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.selection, 1001)
        XCTAssertEqual(server.count("SYNO.Chat.Channel.Anonymous.initiate"), 0)
        XCTAssertTrue(model.pendingConversationStarts.isEmpty)
    }

    func testMembersChangedSinceTheListWasShownAreFoundAndASecondTryWorks() async throws {
        server.addConversations(3, listed: false)
        let model = await model()
        try await server.wait("names") { model.channelMemberIDs.count == 3 }
        let snapshot = try await model.loadQuickSwitcher(), entry = try XCTUnwrap(snapshot.entries.first { $0.channel?.id == 1000 })
        server.members[1000] = [10, 100, 109]
        do { _ = try await model.openQuickSwitch(entry, snapshot: snapshot); XCTFail("Must be reviewed again") } catch { }
        let next = try await model.loadQuickSwitcher(), again = try XCTUnwrap(next.entries.first { $0.channel?.id == 1000 })
        let opened = try await model.openQuickSwitch(again, snapshot: next)
        XCTAssertTrue(opened)
    }

    // MARK: The account's own live updates

    func testSavingAvailabilityIsConfirmedAlthoughItsOwnUpdateInterruptsTheRead() async throws {
        let model = await model()
        try await server.wait("live") { model.liveStatus == .live }
        let original = try await model.loadManualPresence()
        var interruptions = 2, writes = 0
        server.override = { [unowned self] name, fields in
            if name == "SYNO.Chat.User.set" {
                writes += 1
                var me = server.users[0]; me["user_props"] = ["description": "", "is_always_offline": true]; server.users[0] = me
                return .data([:])
            }
            // The update arrives while the confirming read is still on its way.
            if name == "SYNO.Chat.User.list", writes == 1, interruptions > 0 {
                interruptions -= 1
                event("client.user.update", ["user_id": 10], in: model)
            }
            return nil
        }
        let saved = try await model.setManualPresence(away: true, original: original)
        XCTAssertTrue(saved.away)
        XCTAssertEqual(interruptions, 0)
        XCTAssertFalse(model.manualPresenceNeedsRefresh)
        XCTAssertEqual(writes, 1)
    }

    private func pinnedPost(sticky: Bool = false, tags: [[String: Any]] = []) -> [String: Any] {
        ["post_id": 100, "channel_id": 23, "creator_id": 10, "type": "normal", "message": "Plan", "create_at": 1000, "last_pin_at": 2000, "is_sticky": sticky, "hashtags_additional": tags]
    }

    func testKeepingAPinOnTopAndTaggingAreConfirmedDespiteTheirOwnUpdate() async throws {
        server.posts = [pinnedPost()]
        let model = await model()
        model.selection = 23
        try await server.wait("history") { model.liveStatus == .live && model.posts.count == 1 && !model.loadingHistory }
        try await Task.sleep(nanoseconds: 300_000_000)
        var interrupt = false, writes = 0
        server.override = { [unowned self] name, fields in
            if name == "SYNO.Chat.Post.stick" { writes += 1; interrupt = true; server.posts = [pinnedPost(sticky: true)]; return .data([:]) }
            if name == "SYNO.Chat.Post.Hashtag.set" { writes += 1; interrupt = true; server.posts = [pinnedPost(sticky: true, tags: [["hashtag": "topic", "user_id": 10]])]; return .data([:]) }
            if name == "SYNO.Chat.Post.list", fields["prev_count"] == "0", interrupt {
                interrupt = false
                event("client.post.update", ["channel_id": 23, "post_id": 100], in: model)
            }
            return nil
        }
        let kept = await model.setPinSticky(try XCTUnwrap(model.posts.first), enabled: true)
        XCTAssertTrue(kept, model.error ?? "")
        XCTAssertNil(model.error)
        XCTAssertFalse(model.pinStateNeedsRefresh.contains(100))
        XCTAssertFalse(interrupt)

        interrupt = true
        let source = try await model.postHashtags(try XCTUnwrap(model.posts.first))
        XCTAssertFalse(interrupt)
        let tagged = try await model.changeAdditionalHashtag(source, hashtag: "topic", enabled: true)
        XCTAssertEqual(tagged.additional.map(\.hashtag), ["topic"])
        XCTAssertTrue(model.postHashtagsNeedRefresh.isEmpty)
        XCTAssertEqual(writes, 2)
    }

    func testNameFormatChangedOnAnotherDeviceIsAppliedAfterOneRead() async throws {
        server.addConversations(1, listed: true)
        let model = await model()
        try await server.wait("live") { model.liveStatus == .live }
        try await Task.sleep(nanoseconds: 300_000_000)
        let before = server.count("SYNO.Chat.User.Preference.get")
        // The event itself shows that nothing changed, or belongs to someone else. Only the notification pause is read.
        event("client.user.update", ["user_id": 10, "user_props": ["preference": ["prefer_user_name_format": "nickname"]]], in: model)
        event("client.user.update", ["user_id": 100], in: model)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(server.count("SYNO.Chat.User.Preference.get"), before + 1)
        server.nameFormat = "username"
        for _ in 0..<5 { event("client.user.update", ["user_id": 10], in: model) }
        try await server.wait("usernames") { title(1000, in: model) == "person100" }
        XCTAssertEqual(server.count("SYNO.Chat.User.Preference.get"), before + 3, "One read for the pause and one for the name format")
    }
}
