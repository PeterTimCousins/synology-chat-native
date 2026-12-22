import XCTest
@testable import SynologyChatNative

@MainActor
final class NativeConversationBootstrapTests: XCTestCase {
    private func channel(_ id: Int64, type: String = "anonymous", more: [String: Any] = [:]) throws -> ChatChannel {
        let value: [String: Any] = ["channel_id": id, "name": "", "type": type, "encrypted": false, "unread": 0].merging(more) { _, new in new }
        return try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: value))
    }

    func testListedMembersNeedNoFurtherRead() throws {
        let channels = try [channel(93, more: ["members": [10, 6], "total_member_count": 2]), channel(94, more: ["members": [10, 7, 6]])]
        let result = NativeConversationBootstrap.resolve(channels: channels, names: [:], currentUserID: 10)
        XCTAssertEqual(result.memberIDs, [93: [6, 10], 94: [6, 7, 10]])
        XCTAssertTrue(result.unresolved.isEmpty)
    }

    func testAnUnusableMemberListIsReadInsteadAndNeverFailsTheConversation() throws {
        let unusable: [[String: Any]] = [
            [:], ["members": NSNull()], ["members": []], ["members": ["10", "6"]], ["members": "10,6"], ["members": [["user_id": 10]]],
            ["members": [6, 7], "total_member_count": 2], ["members": [10, 6, 6], "total_member_count": 3], ["members": [10, 0], "total_member_count": 2],
            ["members": [10, 6], "total_member_count": 3], ["members": [10]]
        ]
        for more in unusable {
            let result = NativeConversationBootstrap.resolve(channels: [try channel(93, more: more)], names: [:], currentUserID: 10)
            XCTAssertTrue(result.memberIDs.isEmpty, "\(more)")
            XCTAssertEqual(result.unresolved, [93], "\(more)")
            XCTAssertNil(result.titles[93], "Unknown members are not a name")
        }
        let unknownOwner = NativeConversationBootstrap.resolve(channels: [try channel(93, more: ["members": [10, 6]])], names: [:], currentUserID: nil)
        XCTAssertEqual(unknownOwner.unresolved, [93])
    }

    func testNamedChannelsAndKnownBotsDoNotNeedMemberLookup() throws {
        let channels = try [channel(1, type: "public", more: ["name": "General"]), channel(90, type: "chatbot", more: ["creator_id": 8]), channel(5, type: "synobot"), channel(93)]
        let result = NativeConversationBootstrap.resolve(channels: channels, names: [8: "Calendar"], currentUserID: 10)
        XCTAssertEqual(result.unresolved, [93])
        XCTAssertEqual(result.titles, [90: "Calendar"])
    }

    func testUnreadThenRecentConversationsAreReadFirst() throws {
        let channels = try [channel(1, more: ["channel_order_time": 5]), channel(2, more: ["channel_order_time": 9]),
                            channel(3, more: ["channel_order_time": 1, "unread": 2]), channel(4, more: ["channel_order_time": 9])]
        XCTAssertEqual(NativeConversationBootstrap.readingOrder(channels), [3, 2, 4, 1])
    }

    func testReadsStopWhenTheConnectionIsLostButLeaveOutOneRefusedConversation() async throws {
        var calls: [Int64] = []
        let some = try await NativeMemberReads.all([1, 2, 3, 4, 5, 6], tolerant: true) { id in
            calls.append(id)
            if id == 2 { throw ChatAPIError.server(117) }
            return [id, 10]
        }
        XCTAssertEqual(Set(calls), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(Set(some.members.keys), [1, 3, 4, 5, 6]); XCTAssertTrue(some.complete)
        for error in [ChatAPIError.server(106), .http(401), .unsupportedAPI] {
            calls = []
            do {
                _ = try await NativeMemberReads.all(Array(1...40), tolerant: true) { id in calls.append(id); throw error }
                XCTFail("\(error) must not look like missing members")
            } catch { }
            XCTAssertLessThanOrEqual(calls.count, NativeMemberReads.limit)
        }
        calls = []
        let partial = try await NativeMemberReads.all(Array(1...40), tolerant: true) { id in
            calls.append(id)
            if id > 2 { throw ChatAPIError.connection }
            return [id, 10]
        }
        XCTAssertEqual(Set(partial.members.keys), [1, 2]); XCTAssertFalse(partial.complete)
        XCTAssertLessThanOrEqual(calls.count, NativeMemberReads.limit + 2)
        do { _ = try await NativeMemberReads.all([1], tolerant: false) { _ in throw ChatAPIError.connection }; XCTFail("A strict read needs every answer") } catch { }
    }

    func testCancelledAndTLSFailuresCannotBeDowngradedToMissingNames() {
        for error: Error in [CancellationError(), URLError(.cancelled), URLError(.secureConnectionFailed), URLError(.serverCertificateUntrusted), URLError(.serverCertificateHasUnknownRoot), URLError(.clientCertificateRequired), URLError(.appTransportSecurityRequiresSecureConnection), URLError(.userAuthenticationRequired)] {
            XCTAssertFalse(NativeConversationBootstrap.canDeferMemberFailure(error))
        }
        for error: Error in [URLError(.timedOut), URLError(.notConnectedToInternet), ChatAPIError.server(404), ChatAPIError.server(117), ChatAPIError.invalidResponse] {
            XCTAssertTrue(NativeConversationBootstrap.canDeferMemberFailure(error))
        }
    }
}
