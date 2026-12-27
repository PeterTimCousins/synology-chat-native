import XCTest
@testable import SynologyChatNative

@MainActor final class ChatConfirmationTests: XCTestCase {
    private var before: [TimeInterval] = []
    override func setUp() async throws { before = ChatConfirmation.delays; ChatConfirmation.delays = [0, 0.01, 0.01] }
    override func tearDown() async throws { ChatConfirmation.delays = before }

    private func reads(until last: Int, accepted: Bool = true, failing error: Error) async -> (count: Int, worked: Bool) {
        var count = 0
        do {
            try await ChatConfirmation.settled(after: accepted) { count += 1; if count < last { throw error } }
            return (count, true)
        } catch { return (count, false) }
    }
    func testAResultThatLagsBehindIsReadAgain() async {
        let late = await reads(until: 3, failing: ChatAPIError.invalidResponse)
        XCTAssertEqual(late.count, 3); XCTAssertTrue(late.worked)
        let never = await reads(until: 99, failing: ChatTransferError(interfaceKey: "The channel is still listed. Closing remains unconfirmed; check its status again."))
        XCTAssertEqual(never.count, 3); XCTAssertFalse(never.worked)
    }
    func testWaitingDoesNotFollowARefusalASignOutOrAnUnsentChange() async {
        for error in [ChatAPIError.server(404), CancellationError()] as [Error] {
            let result = await reads(until: 2, failing: error)
            XCTAssertEqual(result.count, 1); XCTAssertFalse(result.worked)
        }
        let unsent = await reads(until: 2, accepted: false, failing: ChatAPIError.invalidResponse)
        XCTAssertEqual(unsent.count, 1); XCTAssertFalse(unsent.worked)
    }

    private func connected(_ type: String, acls: [String]) async throws -> (SessionTestServer, NativeChatPreviewModel) {
        let server = SessionTestServer(); server.acls = acls
        server.channels = [SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]), SessionTestServer.channel(23, type: type)]
        server.extraAPIs = ["SYNO.Chat.Channel.Named"]
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.connected && model.liveStatus == .live }
        _ = try await model.loadChannelDetails(channelID: 23)
        return (server, model)
    }
    func testLeavingWaitsForAListThatLagsBehind() async throws {
        let (server, model) = try await connected("private", acls: ["channel_disjoin", "channel_set"])
        var lists = 0, left = false
        let all = server.channels
        server.answers["SYNO.Chat.Channel.Named.disjoin"] = { _ in left = true; return [:] }
        server.answers["SYNO.Chat.Channel.list"] = { _ in
            if left { lists += 1 }
            return ["channels": lists > 1 ? Array(all.prefix(1)) : all]
        }
        let channel = try XCTUnwrap(model.channels.first { $0.id == 23 })
        try await model.leaveDiscoveredChannel(channel)
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Channel.Named.disjoin" }.count, 1)
        XCTAssertFalse(model.channels.contains { $0.id == 23 })
    }
    func testAChannelThatStaysListedIsStillReported() async throws {
        let (server, model) = try await connected("private", acls: ["channel_disjoin", "channel_set"])
        server.answers["SYNO.Chat.Channel.Named.disjoin"] = { _ in [:] }
        let channel = try XCTUnwrap(model.channels.first { $0.id == 23 })
        do { try await model.leaveDiscoveredChannel(channel); XCTFail("Still listed") }
        catch let failure as ChatChannelMembershipFailure { XCTAssertTrue(failure.uncertain) }
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Channel.Named.disjoin" }.count, 1)
    }
}
