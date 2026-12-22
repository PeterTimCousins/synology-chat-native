import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Channel headers, sidebar rows, browsers and member lists, with made-up people.
@MainActor final class NativeChannelPresentationTests: XCTestCase {
    private func person(_ id: Int, _ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["user_id": id, "username": name.lowercased(), "nickname": name, "type": "human", "human_type": "dsm", "status": "online"].merging(more) { $1 }
    }
    private func decoded<T: Decodable>(_ type: T.Type, _ value: [String: Any]) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }
    private func channel(_ id: Int, _ type: String, _ more: [String: Any] = [:]) throws -> ChatChannel {
        try decoded(ChatChannel.self, SessionTestServer.channel(id, type: type, more: more))
    }
    private func connected(_ server: SessionTestServer) async throws -> NativeChatPreviewModel {
        let model = server.model()
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }

    /// Searched outside async code, where these optional calls are reliable.
    private func element(_ role: NSAccessibility.Role, _ label: String, in root: NSView) -> AnyObject? {
        var pending: [AnyObject] = [root], seen = Set<ObjectIdentifier>()
        while let item = pending.popLast() {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            if item.accessibilityRole?() == role, item.accessibilityLabel?() == label { return item }
            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            // A table in an offscreen window does not list its rows, but their views are there.
            pending += (item as? NSView)?.subviews ?? []
        }
        return nil
    }
    private func press(_ label: String, in root: NSView) -> Bool { element(.button, label, in: root)?.accessibilityPerformPress?() == true }
    private func value(_ label: String, in root: NSView) -> String? { (element(.button, label, in: root)?.accessibilityValue?() as Any?) as? String }
    private func save(_ host: NSView, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"], let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: image)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    // MARK: Purpose

    func testOnlyWebAddressesInAPurposeBecomeLinks() throws {
        let text = "Plan: https://example.com/plan and ftp://example.com/x, mail team@example.com, https://example.com/plan"
        let links = try XCTUnwrap(ChatPurposeLinks.attributed(text))
        XCTAssertEqual(String(links.characters), text)
        XCTAssertEqual(links.runs.compactMap { $0.link?.absoluteString }, ["https://example.com/plan", "https://example.com/plan"])
        XCTAssertEqual(ChatPurposeLinks.destinations(text).map(\.absoluteString), ["https://example.com/plan"])
        XCTAssertNil(ChatPurposeLinks.attributed("Weekly design review"))
        XCTAssertEqual(ChatPurposeLinks.singleLine(" One\n\r\n two \nthree"), "One two three")
        var opened: [URL] = []
        let action = ChatPurposeLinks.action { opened.append($0); return true }
        action(URL(string: "file:///etc/hosts")!); action(URL(string: "https://example.com/plan")!)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.com/plan"])
    }

    func testAHeaderLinkLiesAboveTheTitleButtonWhichStillOpensDetails() async throws {
        try await checkHeaderLink("https://example.com/plan\nis the plan", link: [60, 120], words: [190, 210])
        // The second text is longer than the header, and the last link lies past its edge.
        try await checkHeaderLink("See the https://example.com/plan " + String(repeating: "for this quarter ", count: 8) + "https://example.com/more", link: [90, 150], words: [40, 240, 380])
    }
    private func checkHeaderLink(_ text: String, link: [CGFloat], words: [CGFloat]) async throws {
        var details = 0
        let header = Button { details += 1 } label: {
            HStack(spacing: 10) {
                Image(systemName: "number")
                VStack(alignment: .leading, spacing: 3) { Text("design-review").font(.system(size: 18, weight: .bold)); NativeHeaderSubtitle(text: text) }
                Spacer(minLength: 0)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).modifier(NativeHeaderPurposeLinks(text: text) { _ in true }).frame(width: 400, height: 68)
        let host = NSHostingView(rootView: header.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 400, height: 68), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async throws { for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) } }
        func click(_ x: CGFloat, fromTop y: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 68 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            try await settle()
        }
        try await settle()
        try await click(60, fromTop: 24)
        XCTAssertEqual(details, 1)
        for x in link {
            try await click(x, fromTop: 47)
            XCTAssertEqual(details, 1, "The link lies above the title button at \(x)")
        }
        for (index, x) in words.enumerated() {
            try await click(x, fromTop: 47)
            XCTAssertEqual(details, index + 2, "The words beside the link do not open the details at \(x)")
        }
        // SwiftUI ignores synthetic clicks on links in text, so opening itself is covered by the test above.
        XCTAssertNotNil(element(.link, "https://example.com/plan", in: host), "The link is not offered to VoiceOver")
    }

    func testABotConversationShowsTheBotsPurposeAndFollowsTheDirectory() async throws {
        XCTAssertEqual(try decoded(ChatBotIntroduction.self, ["purpose": " Reports builds \n", "welcome_note": "Hi"]).purposeText, "Reports builds")
        for props in [[:], ["purpose": ""], ["purpose": 4]] as [[String: Any]] {
            let value = try decoded(ChatBotIntroduction.self, props.merging(["welcome_note": "Hi"]) { $1 })
            XCTAssertNil(value.purposeText); XCTAssertEqual(value.note, "Hi")
        }
        let server = SessionTestServer()
        func bot(_ purpose: String) -> [String: Any] { person(14, "Build", ["type": "bot", "bot_type": "chatbot", "has_url": true, "chatbot_props": ["purpose": purpose]]) }
        server.users = [SessionTestServer.me, bot("Reports builds")]
        let model = try await connected(server)
        let chat = try channel(34, "chatbot", ["name": "", "creator_id": 14]), other = try channel(35, "chatbot", ["name": "", "creator_id": 99])
        XCTAssertEqual(model.conversationDescription(chat), "Reports builds")
        XCTAssertEqual(model.conversationDescription(other), "Bot conversation")
        server.users[1] = bot("Reports deployments")
        try await model.refreshUserProfiles()
        XCTAssertEqual(model.conversationDescription(chat), "Reports deployments")
        server.users[1] = bot("")
        try await model.refreshUserProfiles()
        XCTAssertEqual(model.conversationDescription(chat), "Bot conversation")
        XCTAssertEqual(model.conversationDescription(try channel(36, "private", ["purpose": " Plans ", "encrypted": true])), "Encrypted · Plans")
        XCTAssertEqual(model.conversationDescription(try channel(36, "public")), "Public channel")
    }

    // MARK: Header

    func testMemberCountUsesOnlyMembersThatAreAlreadyKnown() async throws {
        let server = SessionTestServer()
        server.users = [SessionTestServer.me, person(11, "Ann"), person(12, "Ben"), person(13, "Cara", ["is_disabled": true])]
        server.channels = [SessionTestServer.channel(23, more: ["members": [10, 11, 12, 13, 77], "total_member_count": 5]),
                           SessionTestServer.channel(24, more: ["total_member_count": 5]),
                           SessionTestServer.channel(31, type: "anonymous", more: ["name": "", "members": [10, 11], "total_member_count": 2]),
                           SessionTestServer.channel(32, type: "anonymous", more: ["name": "", "members": [10, 11, 12], "total_member_count": 3])]
        server.members = [31: [10, 11], 32: [10, 11, 12]]
        let model = try await connected(server)
        func count(_ id: Int64) -> Int? { model.channels.first { $0.id == id }.flatMap(model.headerMemberCount) }
        XCTAssertEqual(count(23), 3, "Deactivated and unknown people are left out")
        XCTAssertNil(count(24), "The members were never listed"); XCTAssertNil(count(31), "Two people need no number"); XCTAssertEqual(count(32), 3)
        XCTAssertNil(model.headerMemberCount(try channel(5, "synobot"))); XCTAssertNil(model.headerMemberCount(try channel(34, "chatbot", ["members": [10, 14]])))
        for ids in [[11, 12], [10, 10], [10, 0], [10, 11]] {
            XCTAssertNil(try channel(23, "public", ["members": ids, "total_member_count": 3]).namedMembers(including: 10), "\(ids)")
        }
        server.channels[0]["members"] = [10, 11]; server.channels[0]["total_member_count"] = 2
        model.handleLiveEvent(.init(name: "client.channel.disjoin", payload: .object(["channel_id": .number(23), "user_id": .number(12)])))
        try await server.wait("the new count") { count(23) == 2 }
    }

    func testEncryptedConversationsAreMarkedInTheSidebar() async throws {
        XCTAssertEqual(try ["public", "private"].map { try channel(1, $0).channelSymbol }, ["number", "lock"])
        XCTAssertEqual(try channel(1, "private", ["encrypted": true]).channelSymbol, "lock.shield")
        let server = SessionTestServer(); server.users = [SessionTestServer.me, person(11, "Ann")]
        server.channels.append(SessionTestServer.channel(31, type: "anonymous", more: ["name": "", "members": [10, 11], "total_member_count": 2])); server.members[31] = [10, 11]
        let model = try await connected(server)
        let plain = try channel(31, "anonymous", ["name": ""]), encrypted = try channel(31, "anonymous", ["name": "", "encrypted": true])
        XCTAssertEqual(model.sidebarLabel(plain), "Ann, online"); XCTAssertEqual(model.sidebarLabel(encrypted), "Ann, Encrypted"); XCTAssertNil(model.directPresence(encrypted))
        XCTAssertEqual(model.sidebarLabel(try channel(8, "private", ["name": "Secret", "encrypted": true])), "Secret, Encrypted")
        XCTAssertEqual(model.sidebarLabel(try channel(8, "private", ["name": "Plain"])), "Plain")
    }

    func testACollapsedSectionAddsUpItsBadges() throws {
        let channels = try [channel(1, "public", ["unread": 9]), channel(2, "public", ["unread": 9, "unread_mention": 2]),
                            channel(3, "anonymous", ["unread": 4]), channel(4, "private", ["unread_thread": ["7": 1]]), channel(5, "private", ["encrypted": true, "unread": 3])]
        XCTAssertEqual(ChatSidebarSection(group: .unread, channels: channels).badgeUnreadCount, 10)
        XCTAssertEqual(ChatSidebarSection(group: .channels, channels: [channels[0]]).badgeUnreadCount, 0)
        XCTAssertEqual(ChatSidebarSection(group: .channels, channels: []).badgeUnreadCount, 0)
        XCTAssertEqual(ChatSidebarSection(group: .channels, channels: try (1...3).map { try channel($0, "anonymous", ["unread": 9000]) }).badgeUnreadCount, 9999)
    }

    func testCollapsingASectionInTheWindowShowsItsTotal() async throws {
        let server = SessionTestServer()
        server.channels = [SessionTestServer.channel(23), SessionTestServer.channel(24, type: "private", more: ["unread": 7, "unread_mention": 2, "unread_thread": ["9": 1]])]
        let model = try await connected(server)
        let host = NSHostingView(rootView: NativeChatPreviewView(model: model).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async throws { for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) } }
        try await settle()
        XCTAssertNotEqual(value("Collapse Channels", in: host), "3 unread", "The rows show their own badges")
        XCTAssertTrue(press("Collapse Channels", in: host))
        try await settle()
        XCTAssertEqual(value("Expand Channels", in: host), "3 unread")
        try save(host, "channels-collapsed")
    }

    // MARK: Lists

    func testBrowsersGuestsAndQuickSwitcherRender() async throws {
        let server = SessionTestServer(), props: [String: Any] = ["hide_from_user": false, "purpose": "Posts build results", "welcome_note": ""]
        server.extraAPIs = ["SYNO.Chat.Admin.Setting", "SYNO.Chat.Channel.GuestUser"]; server.acls = ["guest_manage", "channel_anonymous", "channel_set"]
        server.users = [SessionTestServer.me, person(11, "Ann"), person(42, "Gail Guest", ["human_type": "guest"]),
                        person(14, "Build", ["type": "bot", "bot_type": "chatbot", "creator_id": 11, "chatbot_props": props]), person(15, "Alerts", ["type": "bot", "bot_type": "chatbot", "creator_id": 0, "chatbot_props": props])]
        server.channels = [SessionTestServer.channel(23, more: ["creator_id": 11, "purpose": "Weekly design review.\nNotes: https://example.com/notes", "total_member_count": 3, "channel_order_time": Date().timeIntervalSince1970 * 1000]),
                           SessionTestServer.channel(24, type: "private", more: ["creator_id": 99, "channel_order_time": 1_700_000_000_000]),
                           SessionTestServer.channel(25, type: "private", more: ["encrypted": true, "creator_id": 10, "channel_order_time": 1_690_000_000_000])]
        server.answers = ["SYNO.Chat.Channel.list": { fields in fields["is_joined"] == "false" ? ["channels": [SessionTestServer.channel(26, more: ["creator_id": 11, "is_joined": false])]] : nil },
                          "SYNO.Chat.Admin.Setting.get": { _ in ["allow_guest": true] },
                          "SYNO.Chat.Channel.GuestUser.list": { _ in ["guests": [["guest_id": 1, "expire_at": 0, "status": "registered", "user_id": 42, "email": "gail@example.invalid"],
                                                                                    ["guest_id": 2, "expire_at": 0, "status": "uninvited", "user_id": 0, "email": "waiting@example.invalid"]]] }]
        let model = try await connected(server); model.selection = 24
        await model.refreshChannelPermissions()
        _ = try await renderEvidence(NativeBotBrowserView(model: model), name: "channels-bots", width: 700, height: 520)
        _ = try await renderEvidence(NativeChannelBrowserView(model: model), name: "channels-browser", width: 740, height: 590)
        _ = try await renderEvidence(NativeQuickSwitcherView(model: model), name: "channels-switcher", width: 650, height: 560)
        _ = try await renderEvidence(NativeChannelGuestsView(model: model, channelID: 24), name: "channels-guests", width: 650, height: 590)
        _ = try await renderEvidence(NativeChannelDetailsView(model: model, channelID: 23), name: "channels-details", width: 620, height: 570)
        XCTAssertFalse(server.calls.contains { $0.hasPrefix("SYNO.Chat.Channel.GuestUser.") && !$0.hasSuffix(".list") })
    }

    func testCreatorsAreNamedInTheBrowsers() async throws {
        let server = SessionTestServer(); server.users = [SessionTestServer.me, person(11, "Ann")]
        let model = try await connected(server)
        XCTAssertEqual(model.creatorCaption(11), "Created by Ann"); XCTAssertNil(model.creatorCaption(99)); XCTAssertNil(model.creatorCaption(nil))
        XCTAssertNil(model.creatorCaption(0)); XCTAssertEqual(model.creatorCaption(0, namesSystem: true), "Created by System User")
        let bot: [String: Any] = ["user_id": 16, "nickname": "Build", "type": "bot", "bot_type": "chatbot", "chatbot_props": ["hide_from_user": false, "purpose": "", "welcome_note": ""]]
        let plain = try decoded(ChatBotSummary.self, bot), made = try decoded(ChatBotSummary.self, bot.merging(["creator_id": 11]) { $1 })
        XCTAssertNil(plain.creator_id); XCTAssertEqual(made.creator_id, 11); XCTAssertTrue(plain.available)
        XCTAssertEqual(made, try decoded(ChatBotSummary.self, bot.merging(["creator_id": 11, "nickname": "Build"]) { $1 }), "A second read of the same bot is no conflict")
        XCTAssertNil(try decoded(ChatBotSummary.self, bot.merging(["creator_id": "?"]) { $1 }).creator_id)
    }

    func testQuickSwitcherShowsWhenAConversationWasLastActive() async throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 18)))
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 14, minute: 5)))
        let spring = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 14, minute: 5)))
        let earlier = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 2, hour: 14, minute: 5)))
        for (format, time) in [("H:i", "14:05"), ("h:i a", "02:05 pm")] {
            let server = SessionTestServer(); server.extraAPIs = ["SYNO.Core.UserSettings", "SYNO.Core.Desktop.Initdata"]
            server.answers = ["SYNO.Core.UserSettings.get": { _ in ["Personal": ["dateFormat": "d/m/Y", "timeFormat": format]] },
                              "SYNO.Core.Desktop.Initdata.get_user_service": { _ in ["Session": ["date_format": "Y-m-d", "time_format": "H:i"]] }]
            let model = try await connected(server)
            func activity(_ date: Date?) throws -> String? {
                let order = date.map { $0.timeIntervalSince1970 * 1000 } ?? 0
                let snapshot = try ChatQuickSwitchSnapshot.build(users: [decoded(ChatUser.self, SessionTestServer.me)], channels: [channel(23, "public", ["channel_order_time": order])],
                                                                 members: [:], ownerID: 10, canStart: false, blockedBots: [], epoch: 0)
                return model.lastActivity(try XCTUnwrap(snapshot.entries.first), now: now)
            }
            XCTAssertNil(try activity(nil)); XCTAssertEqual(try activity(today), time)
            XCTAssertEqual(try activity(spring), "Mar 2, " + time); XCTAssertEqual(try activity(earlier), "02/03/2024, " + time)
        }
    }

    func testRegisteredGuestsAreNamedAndTheListCanBeFiltered() async throws {
        let server = SessionTestServer()
        server.users = [SessionTestServer.me, person(42, "Gail Guest", ["human_type": "guest", "username": "guest_gail@example.invalid"]),
                        person(43, "plain@example.invalid", ["human_type": "guest"])]
        let model = try await connected(server)
        func guest(_ id: Int, user: Int, _ email: String) throws -> ChatChannelGuest {
            try decoded(ChatChannelGuest.self, ["guest_id": id, "expire_at": 0, "status": user > 0 ? "registered" : "uninvited", "user_id": user, "email": email])
        }
        let gail = try guest(1, user: 42, "gail@example.invalid"), plain = try guest(2, user: 43, "Plain@example.invalid")
        let waiting = try guest(3, user: 0, "waiting@example.invalid"), unknown = try guest(4, user: 90, "unknown@example.invalid")
        XCTAssertEqual([gail, plain, waiting, unknown].map(model.guestName), ["Gail Guest", nil, nil, nil])
        func found(_ query: String) -> [Int64] { [gail, plain, waiting, unknown].filter { model.guestMatches($0, query) }.map(\.id) }
        XCTAssertEqual(found(" "), [1, 2, 3, 4]); XCTAssertEqual(found("Guest"), [1]); XCTAssertEqual(found("WAITING"), [3]); XCTAssertEqual(found("nobody"), [])
    }

    // MARK: Removing members

    func testTheCreatorOfAPrivateChannelCanBeRemovedAndRefusalsAreTold() async throws {
        let server = SessionTestServer(); server.extraAPIs = ["SYNO.Chat.Channel.Named"]; server.acls = ["channel_kick"]
        server.users = [SessionTestServer.me, person(11, "Ann"), person(12, "Visitor", ["human_type": "guest"])]
        server.channels = [SessionTestServer.channel(24, type: "private", more: ["creator_id": 11]), SessionTestServer.channel(23, more: ["creator_id": 11])]
        server.members = [24: [10, 11, 12]]
        let model = try await connected(server)
        await model.refreshChannelPermissions()
        let ann = try XCTUnwrap(model.directoryUser(11)), named = try XCTUnwrap(model.channels.first { $0.id == 24 }), open = try XCTUnwrap(model.channels.first { $0.id == 23 })
        XCTAssertTrue(model.canRemoveMember(ann, channel: named)); XCTAssertFalse(model.canRemoveMember(ann, channel: open))
        XCTAssertFalse(model.canRemoveMember(try XCTUnwrap(model.directoryUser(10)), channel: named)); XCTAssertFalse(model.canRemoveMember(try XCTUnwrap(model.directoryUser(12)), channel: named))
        func remove() async -> Error? { do { try await model.removeMember(11, channelID: 24); return nil } catch { return error } }
        func kicks() -> Int { server.calls.filter { $0 == "SYNO.Chat.Channel.Named.kick" }.count }
        // The synthetic server refuses what it was not told to answer.
        var problem = await remove()
        XCTAssertEqual(problem.flatMap(ChatMemberRemoval.refusal), ChatAPIError.server(102).message()); XCTAssertEqual(kicks(), 1)
        // The request went through, but the connection was lost before it could be checked.
        server.answers["SYNO.Chat.Channel.Named.kick"] = { _ in server.unreachable = true; return [:] }
        problem = await remove()
        XCTAssertNotNil(problem); XCTAssertNil(problem.flatMap(ChatMemberRemoval.refusal)); XCTAssertEqual(kicks(), 2)
        server.unreachable = false
        server.answers["SYNO.Chat.Channel.Named.kick"] = { _ in server.members[24] = [10, 12]; return [:] }
        try await server.wait("reconnected") { model.canInteract }
        problem = await remove()
        XCTAssertNil(problem); XCTAssertEqual(kicks(), 3)
        for error in [ChatAPIError.connection, .server(117), .invalidResponse, .http(502)] { XCTAssertNil(ChatMemberRemoval.refusal(error), "\(error)") }
    }

    // MARK: Layout

    func testHeaderAndSidebarFitNarrowWindowsInBothStyles() async throws {
        let server = SessionTestServer()
        server.users = [SessionTestServer.me, person(11, "Ann"), person(12, "Ben"), person(14, "Build", ["type": "bot", "bot_type": "chatbot", "has_url": true, "chatbot_props": ["purpose": "Posts build results from https://builds.example.com"]])]
        server.channels = [
            SessionTestServer.channel(5, type: "synobot", more: ["creator_id": 10]),
            SessionTestServer.channel(23, more: ["name": "design-review", "purpose": "Weekly review. Notes: https://example.com/notes\nBring sketches and a list of open questions", "members": [10, 11, 12], "total_member_count": 3]),
            SessionTestServer.channel(24, type: "private", more: ["name": "release-planning", "unread": 3, "unread_mention": 2]),
            SessionTestServer.channel(25, type: "private", more: ["name": "board-only", "encrypted": true]),
            SessionTestServer.channel(31, type: "anonymous", more: ["name": "", "members": [10, 11], "total_member_count": 2]),
            SessionTestServer.channel(32, type: "anonymous", more: ["name": "", "encrypted": true, "unread": 1, "members": [10, 11], "total_member_count": 2]),
            SessionTestServer.channel(34, type: "chatbot", more: ["name": "", "creator_id": 14])
        ]
        server.members = [5: [10], 23: [10, 11, 12], 31: [10, 11], 32: [10, 11], 34: [10, 14]]
        let model = try await connected(server)
        for (id, name) in [(23, "channel"), (34, "bot")] as [(Int64, String)] {
            model.selection = id; model.loadSelection(); await model.historyTask?.value
            for scheme in [ColorScheme.light, .dark] {
                for width in [1180, 800] as [CGFloat] {
                    let image = try await renderEvidence(NativeChatPreviewView(model: model).environment(\.colorScheme, scheme), name: "channels-\(name)-\(Int(width))-\(scheme)", width: width, height: 560)
                    XCTAssertEqual(image.size.width, width)
                }
            }
        }
        for scheme in [ColorScheme.light, .dark] {
            _ = try await renderEvidence(NativeChatPreviewView(model: model).environment(\.colorScheme, scheme), name: "channels-sidebar-\(scheme)", width: 900, height: 900)
        }
        let badges = HStack(spacing: 20) {
            ForEach([false, true], id: \.self) { NativeChatAvatar(name: "Ann Lee", size: 24).modifier(NativeEncryptedBadge(encrypted: $0, avatarSize: 24)) }
            ForEach(["number", "lock", "lock.shield"], id: \.self) { Image(systemName: $0).font(.system(size: 14)).foregroundColor(NativeChatColors.muted) }
        }.padding(20).background(NativeChatColors.sidebar)
        for scheme in [ColorScheme.light, .dark] { _ = try await renderEvidence(badges.environment(\.colorScheme, scheme), name: "channels-badges-\(scheme)", width: 260, height: 70) }
    }
}
