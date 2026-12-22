import XCTest
@testable import SynologyChatNative

/// Background member reads go on after another part of the app tried the same read and failed.
@MainActor final class NativeMemberRetryTests: XCTestCase {
    private let memberRead = "SYNO.Chat.Channel.Member.get", list = "SYNO.Chat.Channel.list"
    private var server: LoadingTestServer!
    override func setUp() async throws { server = LoadingTestServer() }

    private func start(_ delay: TimeInterval) async throws -> NativeChatPreviewModel {
        server.addConversations(1, listed: false)
        let read = memberRead
        server.override = { name, _ in name == read ? .lost : nil }
        let model = server.model(); model.memberReadRetryDelays = [delay]
        addTeardownBlock { @MainActor in model.signOutLocally(); LoadingTestProtocol.server = nil }
        await server.connect(model)
        try await server.wait("live refresh") { model.liveStatus == .live && self.server.count(self.list) >= 2 }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(title(model), "Conversation 1000 (members unavailable)")
        return model
    }
    private func title(_ model: NativeChatPreviewModel) -> String { model.channels.first { $0.id == 1000 }.map(model.title) ?? "-" }
    private func pause(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    func testAFailedMemberSheetKeepsTheRetry() async throws {
        let model = try await start(1)
        do { _ = try await model.conversationMembers(channelID: 1000); XCTFail() } catch {}
        server.override = nil
        model.handleLiveEvent(.init(name: "client.broadcast", payload: .object([:])))
        try await server.wait("name") { self.title(model) == "Person 100" }
    }
    func testAClosedMemberSheetKeepsTheRetry() async throws {
        let model = try await start(1), read = memberRead
        server.override = { name, _ in name == read ? .held : nil }
        let sheet = Task { try await model.conversationMembers(channelID: 1000) }
        try await server.wait("held") { !self.server.held.isEmpty }
        sheet.cancel(); _ = try? await sheet.value
        server.override = nil
        try await server.wait("name") { self.title(model) == "Person 100" }
    }
    /// The sheet replaces an attempt that is already on its way, not a parked one.
    func testAFailedMemberSheetDuringAnAttemptKeepsTheRetry() async throws {
        let model = try await start(1), read = memberRead
        server.override = { name, _ in name == read ? .held : nil }
        try await server.wait("held attempt") { !self.server.held.isEmpty }
        server.override = { name, _ in name == read ? .lost : nil }
        do { _ = try await model.conversationMembers(channelID: 1000); XCTFail() } catch {}
        server.override = nil
        for item in server.held { item.request.finish(.lost) }
        try await server.wait("name") { self.title(model) == "Person 100" }
    }
    func testThreadsReadMembersAfterAFailedMemberSheet() async throws {
        let model = try await start(3600)
        do { _ = try await model.conversationMembers(channelID: 1000); XCTFail() } catch {}
        server.override = nil
        let reads = server.memberReads.count
        model.readThreadMembersForTesting(try XCTUnwrap(model.channels.first { $0.id == 1000 }))
        try await server.wait("name") { self.title(model) == "Person 100" }
        XCTAssertEqual(server.memberReads.count, reads + 1)
    }
    /// A membership event also ends the claim but leaves the parked entry.
    func testThreadsReadMembersAfterAMembershipEventWhoseRefreshIsSlow() async throws {
        let model = try await start(3600), list = self.list
        server.override = { name, _ in name == list ? .held : nil }
        model.handleLiveEvent(.init(name: "client.channel.update", payload: .object(["channel_id": .integer(1000)])))
        let reads = server.memberReads.count
        model.readThreadMembersForTesting(try XCTUnwrap(model.channels.first { $0.id == 1000 }))
        try await server.wait("name") { self.title(model) == "Person 100" }
        XCTAssertEqual(server.memberReads.count, reads + 1)
    }
    func testAFailedNotificationLookupKeepsTheReconnectRetry() async throws {
        let model = try await start(1), list = self.list, read = memberRead
        server.override = { name, _ in name == list || name == read ? .lost : nil }
        let before = server.count(list)
        model.resyncAfterConnection()
        try await server.wait("failed refresh") { self.server.count(list) > before }
        try await pause(0.1)
        server.override = { name, _ in name == list ? .held : nil }
        let account = ChatAccount(session: .init(baseURL: URL(string: "https://loading.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                  username: "synthetic", importedFromOfficialApp: false)
        let scope = try XCTUnwrap(ChatNotificationAccountScope.make(account: account, userID: 10))
        model.receiveNotification(try XCTUnwrap(ChatNotificationDestination(userInfo: ["nativeAccountScope": scope, "nativeChannelID": "9999", "nativePostID": "5"])))
        try await server.wait("held lookup") { !self.server.held.isEmpty }
        // The retry wakes while the lookup is still waiting.
        try await pause(1.5)
        for item in server.held { item.request.finish(.lost) }
        try await server.wait("lookup failure") { model.notificationLookupFailed }
        server.override = nil
        try await server.wait("name") { self.title(model) == "Person 100" }
    }
}
