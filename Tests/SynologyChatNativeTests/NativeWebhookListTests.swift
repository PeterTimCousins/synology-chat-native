import SwiftUI
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeWebhookListTests: XCTestCase {
    private func bot(_ id: Int, _ kind: String, owner: Int = 10, _ more: [String: Any] = [:]) -> [String: Any] {
        ["user_id": id, "creator_id": owner, "nickname": "Bot \(id)", "type": "bot", "bot_type": kind, "is_disabled": false]
            .merging(more) { _, new in new }
    }
    private func decode(_ value: [String: Any]) throws -> ChatWebhookSummary {
        try JSONDecoder().decode(ChatWebhookSummary.self, from: JSONSerialization.data(withJSONObject: value))
    }
    private func purpose(_ value: [String: Any]) throws -> String? {
        try decode(value).purposeText(owner: 10) { [23: "Team", 24: "Lunch"][$0] }
    }

    func testEachKindSaysWhatItDoes() throws {
        XCTAssertEqual(try purpose(bot(1, "incoming", ["channel_id": 23])), "Posts to Team")
        XCTAssertEqual(try purpose(bot(1, "incoming", ["channel_id": 0])), "Not set up yet")
        XCTAssertEqual(try purpose(bot(1, "incoming", ["channel_id": 99])), "Posts to a conversation that is no longer available")
        XCTAssertEqual(try purpose(bot(1, "incoming", owner: 6, ["channel_id": 99])), "Works in a private conversation")
        XCTAssertEqual(try purpose(bot(1, "outgoing", ["channel_id": 23, "trigger_word": "help"])), "Forwards messages that start with “help” in Team")
        XCTAssertEqual(try purpose(bot(1, "outgoing", ["channel_id": 23, "trigger_word": ""])), "Forwards messages in Team")
        XCTAssertEqual(try purpose(bot(1, "outgoing", owner: 6, ["channel_id": 0, "trigger_word": "help"])), "Forwards messages that start with “help” in any public channel")
        XCTAssertEqual(try purpose(bot(1, "outgoing", ["channel_id": 0, "trigger_word": ""])), "Not set up yet")
        XCTAssertEqual(try purpose(bot(1, "slash", ["slash_props": ["cmd": "lunch", "usage": "today"]])), "Runs when someone enters /lunch today")
        XCTAssertEqual(try purpose(bot(1, "slash", ["slash_props": ["cmd": "lunch", "usage": ""]])), "Runs when someone enters /lunch")
        XCTAssertEqual(try purpose(bot(1, "slash", ["slash_props": ["cmd": ""]])), "Not set up yet")
        XCTAssertEqual(try purpose(bot(1, "chatbot", ["chatbot_props": ["purpose": "Answers questions"]])), "Answers questions")
        XCTAssertEqual(try purpose(bot(1, "chatbot", ["nickname": ""])), "Not set up yet")
    }

    func testMissingOrOddDetailsAreLeftOutAndNeverHideTheIntegration() throws {
        XCTAssertNil(try purpose(bot(1, "incoming"))); XCTAssertNil(try purpose(bot(1, "outgoing", ["channel_id": 23])))
        for odd in [NSNull(), 7, "", [Any](), ["cmd": 3, "usage": [Any](), "purpose": false]] as [Any] {
            let more: [String: Any] = ["slash_props": odd, "chatbot_props": odd, "trigger_word": 5, "create_at": "yesterday"]
            for kind in ["slash", "chatbot", "outgoing"] {
                let entry = try decode(bot(1, kind, more))
                XCTAssertNil(entry.purposeText(owner: 10) { _ in "Team" }); XCTAssertNil(entry.about.createdAt); XCTAssertNil(entry.command)
            }
        }
        for time in [0, -5, 1e30] { XCTAssertNil(try decode(bot(1, "incoming", ["create_at": time])).about.createdAt) }
        XCTAssertEqual(try decode(bot(1, "incoming", ["create_at": 1_577_718_240_000])).about.createdAt, Date(timeIntervalSince1970: 1_577_718_240))
        XCTAssertEqual(ChatWebhookSummary.createdText(name: "Ana", date: "2019-12-30"), "Created by Ana on 2019-12-30")
        XCTAssertEqual(ChatWebhookSummary.createdText(name: "Ana", date: nil), "Created by Ana")
        XCTAssertEqual(ChatWebhookSummary.createdText(name: nil, date: "2019-12-30"), "Created on 2019-12-30")
        XCTAssertNil(ChatWebhookSummary.createdText(name: nil, date: nil))
    }

    func testCallbackAddressesAndTokensAreNotEvenRead() throws {
        for kind in ["incoming", "outgoing", "slash", "chatbot"] {
            for owner in [6, 10] {
                let entry = try decode(bot(1, kind, owner: owner, ["channel_id": 23, "trigger_word": "help", "url": "https://callback.invalid/secret", "token": "secret-token",
                    "slash_props": ["cmd": "lunch", "usage": "", "url": "https://callback.invalid/secret"], "chatbot_props": ["purpose": "Helps", "url": "https://callback.invalid/secret"]]))
                var stored = ""; dump(entry, to: &stored)
                for text in [stored, entry.purposeText(owner: 10) { _ in "Team" } ?? ""] {
                    XCTAssertFalse(text.contains("secret")); XCTAssertFalse(text.contains("callback.invalid"))
                }
            }
        }
    }

    private func server() -> SessionTestServer {
        let server = SessionTestServer()
        server.acls = ["webhook_read", "webhook_create"]
        server.users = [["user_id": 10, "username": "synthetic", "nickname": "Synthetic", "type": "human", "human_type": "dsm"],
                        ["user_id": 6, "username": "ana", "nickname": "Ana", "type": "human", "human_type": "dsm"],
                        bot(31, "incoming", owner: 6, ["channel_id": 99, "create_at": 1_577_718_240_000]),
                        bot(32, "incoming", owner: 6, ["nickname": "Alerts", "channel_id": 40, "create_at": 1_577_718_240_000]),
                        bot(33, "incoming", ["nickname": "Alerts", "channel_id": 23, "create_at": 1_577_718_240_000]),
                        bot(34, "incoming", ["nickname": "Backups", "channel_id": 25, "is_disabled": true]),
                        bot(41, "outgoing", ["nickname": "A webhook with a very long name that needs more room than the row has", "channel_id": 0,
                                             "trigger_word": "a trigger that is long enough to need a second line, and then more than the second line can hold as well",
                                             "create_at": 1_577_718_240_000])]
        server.respond = { call, fields in
            guard call == "SYNO.Chat.Channel.list" else { return nil }
            if fields["is_joined"] == "false" { return ["channels": [SessionTestServer.channel(40, more: ["name": "Open to all", "is_joined": false])]] }
            return ["channels": [SessionTestServer.channel(23), SessionTestServer.channel(25, type: "private", more: ["name": "Locked", "encrypted": true])]]
        }
        return server
    }

    func testTheListNamesEveryVisibleConversationAndKeepsTheOfficialOrder() async throws {
        let server = server(), model = server.model()
        await server.connect(model); defer { model.signOutLocally() }
        let catalogue = try await model.loadWebhooks()
        XCTAssertEqual(catalogue.listed(.incoming).map(\.id), [34, 33, 32, 31], "Own first, newest first, private last")
        XCTAssertEqual(Set(catalogue.knownChannels.keys), [23, 25, 40]); XCTAssertEqual(Set(catalogue.channels.map(\.id)), [23, 40], "An encrypted channel is only named")
        let texts = catalogue.listed(.incoming).map { $0.purposeText(owner: catalogue.ownerID) { catalogue.knownChannels[$0].map(model.title) } }
        XCTAssertEqual(texts, ["Posts to Locked", "Posts to Channel 23", "Posts to Open to all", "Works in a private conversation"])
    }

    func testRowsShowTheirDetails() async throws {
        let server = server(), model = server.model()
        await server.connect(model); defer { model.signOutLocally() }
        for kind in [ChatWebhookKind.incoming, .outgoing] {
            for style in [ColorScheme.dark, .light] {
                _ = try await renderEvidence(NativeWebhooksView.renderFixture(model: model, kind: kind).environment(\.nativeChatStyle, style == .dark ? .dark : .light).preferredColorScheme(style),
                                             name: "integration-rows-\(kind.rawValue)-\(style)", width: 640, height: 560)
            }
        }
        let catalogue = try await model.loadWebhooks(), entry = try XCTUnwrap(catalogue.listed(.outgoing).first)
        let host = NSHostingView(rootView: NativeWebhookRow(model: model, entry: entry, catalogue: catalogue) { }.frame(width: 592))
        XCTAssertEqual(host.fittingSize.width, 592); XCTAssertLessThan(host.fittingSize.height, 110, "Long text stays within its row")
    }
}
