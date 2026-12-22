import AppKit
import SwiftUI
import UserNotifications
import XCTest
@testable import SynologyChatNative

@MainActor final class NativeNotificationContentTests: XCTestCase {
    private let scope = String(repeating: "a", count: 64)
    private func post(_ values: [String: Any] = [:]) throws -> ChatPost {
        let base: [String: Any] = ["post_id": 200, "channel_id": 93, "creator_id": 6, "type": "normal", "message": "Lunch?", "create_at": 1000]
        return try JSONDecoder().decode(ChatPost.self, from: JSONSerialization.data(withJSONObject: base.merging(values) { $1 }))
    }
    private func body(_ values: [String: Any] = [:], sender: String? = "Ann", preview: Bool = true, encrypted: Bool = false,
                      reminder: Bool = false, system: String? = nil) throws -> String {
        ChatNotificationText(post: try post(values), sender: sender, preview: preview, encrypted: encrypted, reminder: reminder,
                             mentionNames: [12: "ben"], systemText: system, language: .english).body
    }

    func testGroupBodiesNameTheSenderForEveryKindOfPost() throws {
        let file: [String: Any] = ["type": "file", "message": "Final", "file_props": ["name": "plan.pdf"]]
        XCTAssertEqual(try body(), "Ann: Lunch?")
        XCTAssertEqual(try body(["thread_id": 5]), "Ann: Lunch?")
        XCTAssertEqual(try body(file), "Ann shared a file: plan.pdf · Final")
        XCTAssertEqual(try body(["type": "sticker", "message": "x"]), "Ann sent a sticker")
        XCTAssertEqual(try body(["type": "vote", "message": "Pizza or pasta?"]), "Ann created a poll: Pizza or pasta?")
        XCTAssertEqual(try body(encrypted: true), "Ann: Encrypted message")
        XCTAssertEqual(try body(["thread_id": 5], encrypted: true), "Ann: Encrypted reply")
        XCTAssertEqual(try body(["message": ""]), "Ann sent a message")
    }
    func testHiddenPreviewsNameTheSenderButNoContent() throws {
        let file: [String: Any] = ["type": "file", "message": "Final", "file_props": ["name": "plan.pdf"]]
        XCTAssertEqual(try body(preview: false), "Ann sent a message")
        XCTAssertEqual(try body(["thread_id": 5], preview: false), "Ann replied in a thread")
        XCTAssertEqual(try body(file, preview: false), "Ann shared a file")
        XCTAssertEqual(try body(["type": "vote"], preview: false), "Ann created a poll")
        XCTAssertEqual(try body(["type": "sticker"], preview: false, encrypted: true), "Ann sent a sticker")
        XCTAssertEqual(try body(sender: nil, preview: false, reminder: true), "Message reminder")
        XCTAssertEqual(try body(file, sender: nil, preview: false), "New message")
    }
    func testTitleThatNamesTheSenderKeepsTheCaptionAndQuestionWithoutRepeatingTheName() throws {
        XCTAssertEqual(try body(sender: nil), "Lunch?")
        XCTAssertEqual(try body(["type": "file", "message": "Final", "file_props": ["name": "plan.pdf"]], sender: nil), "Shared a file: plan.pdf · Final")
        XCTAssertEqual(try body(["type": "vote", "message": "Pizza?"], sender: nil), "Created a poll: Pizza?")
    }
    func testSystemPostsUseTheirReadableText() throws {
        XCTAssertEqual(try body(["type": "system", "message": ""], preview: false, encrypted: true, system: "Ben joined the channel."), "Ben joined the channel.")
        XCTAssertEqual(try body(["type": "system", "message": ""]), "New activity")
    }
    func testMentionTokensBecomeNamesBeforeShorteningExceptInCode() throws {
        XCTAssertEqual(try body(["message": "@u:12 can you check @u:99?"]), "Ann: @ben can you check @u:99?")
        XCTAssertEqual(ChatNotificationText.readable("<pre>@u:12</pre> @u:12 &nbsp;ok 😀@u:12", names: [12: "ben"]), "<pre>@u:12</pre> @ben  ok 😀@ben")
        XCTAssertEqual(ChatNotificationText.readable("<pre>open @u:12", names: [12: "ben"]), "<pre>open @ben")
        let long = String(repeating: "x", count: 496) + " @u:12"
        XCTAssertTrue(try body(["message": long], sender: nil).hasSuffix("x @be"))
    }

    private func model() throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notificationDefaults: nil)
        model.directory = try JSONDecoder().decode([ChatUser].self, from: Data(#"[{"user_id":6,"username":"ann.l","nickname":"Ann","type":"human"},{"user_id":7,"username":"ben","nickname":"Ben","type":"human"}]"#.utf8))
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func channel(_ values: [String: Any]) throws -> ChatChannel {
        let base: [String: Any] = ["channel_id": 93, "name": "", "type": "anonymous", "encrypted": false, "unread": 0]
        return try JSONDecoder().decode(ChatChannel.self, from: JSONSerialization.data(withJSONObject: base.merging(values) { $1 }))
    }
    func testAdministratorChoosesNicknameOrUsernameForTheSender() throws {
        let model = try model(); model.connected = true
        XCTAssertEqual(model.notificationSender(try post()), "Ann")
        for (value, name) in [(false, "ann.l"), (true, "Ann")] {
            model.handleLiveEvent(.init(name: "client.setting.update", payload: .object(["notification_render_nickname": .bool(value)])))
            XCTAssertEqual(model.notificationSender(try post()), name)
        }
        XCTAssertNil(model.notificationSender(try post(["creator_id": 44])))
    }
    func testOnlyAnUnnamedBotOrTwoPersonConversationNamesTheSenderInItsTitle() throws {
        let model = try model()
        XCTAssertFalse(model.notificationTitleNames(6, in: nil))
        XCTAssertFalse(model.notificationTitleNames(6, in: try channel([:])), "Members are not known yet")
        XCTAssertFalse(model.notificationTitleNames(6, in: try channel(["type": "private", "name": "Plans"])))
        XCTAssertTrue(model.notificationTitleNames(6, in: try channel(["type": "chatbot", "creator_id": 6])))
    }
    func testDeletionNoticeKeepsTheQuoteOnlyForReadablePreviews() throws {
        let model = try model()
        func notice(encrypted: Bool = false) throws -> ChatPost {
            try post(["type": "system", "message": "", "system_props": ["event": "post.delete", "trigger_user_id": 6,
                "extra": ["post": ["channel_id": 93, "message": "secret"], "channel": ["channel_id": 93, "type": "private", "name": "Plans", "encrypted": encrypted]]]])
        }
        model.channels = [try channel(["type": "private", "name": "Plans"])]
        XCTAssertEqual(model.notificationSystemText(try notice(), preview: true), "Ann deleted a message in the channel “Plans”.\nsecret")
        XCTAssertEqual(model.notificationSystemText(try notice(), preview: false), "Ann deleted a message in the channel “Plans”.")
        XCTAssertEqual(model.notificationSystemText(try notice(encrypted: true), preview: true), "Ann deleted a message in the channel “Plans”.")
        model.channels = [try channel(["type": "private", "name": "Plans", "encrypted": true])]
        XCTAssertFalse(try XCTUnwrap(model.notificationSystemText(try notice(), preview: true)).contains("secret"))
        XCTAssertNil(model.notificationSystemText(try post(), preview: true))
    }
    func testAReplyNoticeNamesThePersonWhoReplied() throws {
        let model = try model()
        func notice(_ props: [String: Any]) throws -> String? {
            model.notificationSystemText(try post(["type": "system", "message": "", "system_props": props.merging(["event": "comment.create"]) { $1 }]), preview: true)
        }
        XCTAssertEqual(try notice(["trigger_user_id": 6]), "Ann replied in a thread.")
        XCTAssertEqual(try notice([:]), "A member replied in a thread.")
    }

    private func item(_ id: Int, posted: Double = 1000, thread: Int? = nil, date: Date, channel: Int = 93, scope: String? = nil) -> ChatDeliveredNotification {
        .init(identifier: "native-api:\(id)", userInfo: ["nativeAccountScope": scope ?? self.scope, "nativeChannelID": String(channel), "nativePostID": String(id),
            "nativeThreadID": thread.map(String.init) ?? "", "nativePostTime": String(posted)], date: date)
    }
    func testReadReviewClearsReadMessagesAndThreadsWithoutTouchingNewOrUncountedOnes() throws {
        var review = ChatNotificationReadReview()
        let start = Date(timeIntervalSince1970: 1000), before = start.addingTimeInterval(-5), after = start.addingTimeInterval(1)
        let first = review.update([try channel(["unread": 0, "last_view_at": 5000])], requestedAt: start)
        XCTAssertTrue(first.covers(item(1, posted: 4000, date: before), scope: scope), "Read elsewhere before this session")
        XCTAssertFalse(first.covers(item(2, posted: 6000, date: before), scope: scope), "Not counted as unread, but not viewed either")
        XCTAssertFalse(first.covers(item(3, thread: 50, date: before), scope: scope))
        XCTAssertFalse(first.covers(item(1, posted: 4000, date: before, scope: String(repeating: "b", count: 64)), scope: scope))
        XCTAssertTrue(review.update([try channel(["unread": 0, "last_view_at": 5000])], requestedAt: start).isEmpty)

        XCTAssertTrue(review.update([try channel(["unread": 2, "last_view_at": 5000, "unread_thread": ["50": 1, "51": 1]])], requestedAt: start).isEmpty)
        let read = review.update([try channel(["unread": 0, "last_view_at": 5000, "unread_thread": ["50": 0, "51": 1]])], requestedAt: start)
        XCTAssertTrue(read.covers(item(4, posted: 6000, date: before), scope: scope))
        XCTAssertFalse(read.covers(item(5, posted: 7000, date: after), scope: scope), "Arrived while the list was loading")
        XCTAssertTrue(read.covers(item(6, thread: 50, date: before), scope: scope))
        XCTAssertFalse(read.covers(item(7, thread: 51, date: before), scope: scope))
        XCTAssertFalse(read.covers(item(8, date: before, channel: 94), scope: scope))
    }
    func testReadingRemovesOnlyMatchingDeliveredRequests() async throws {
        let removed = expectation(description: "Read notification removed")
        var ids: [String] = []
        let past = Date(timeIntervalSinceNow: -60)
        let items = [item(1, posted: 4000, date: past), item(2, posted: 9000, date: past), item(3, date: past, channel: 94)]
        let notifications = NativeChatNotifications(submit: { _ in }, remove: { ids += $0; removed.fulfill() }, delivered: { items })
        notifications.activateAccount(scope: scope)
        notifications.reviewRead([try channel(["last_view_at": 5000]), try channel(["channel_id": 94, "unread": 1, "last_view_at": 5000])], requestedAt: Date())
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertEqual(ids, ["native-api:1"])
    }
    func testDockBouncesOnceOnlyWhileInactive() async throws {
        var active = true, bounces = 0
        let accepted = expectation(description: "Accepted"); accepted.expectedFulfillmentCount = 2
        let notifications = NativeChatNotifications(submit: { _ in }, authorize: { true }, requestAttention: { bounces += 1 }, applicationIsActive: { active })
        notifications.onDelivery = { _ in accepted.fulfill() }
        notifications.activateAccount(scope: scope); await notifications.enable()
        notifications.deliver(.init(channelID: 93, postID: 1, threadID: nil, title: "Plans", body: "Ann: Hi", sound: false))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(bounces, 0); active = false
        notifications.deliver(.init(channelID: 93, postID: 2, threadID: nil, title: "Plans", body: "Ann: Hi", sound: false))
        await fulfillment(of: [accepted], timeout: 2)
        XCTAssertEqual(bounces, 1)
    }

    private func png() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
    func testImageIsAttachedAndItsTemporaryFileRemovedWhileBadOrSlowDataIsSkipped() async throws {
        let data = try png()
        XCTAssertEqual(NativeNotificationImage.fileExtension(data), "png")
        XCTAssertNil(NativeNotificationImage.write(Data("not an image".utf8)))
        let slow = await NativeNotificationImage.load(wait: 0.05) { try await Task.sleep(nanoseconds: 5_000_000_000); return data }
        XCTAssertNil(slow)
        let accepted = expectation(description: "Accepted")
        var attachments = 0
        let notifications = NativeChatNotifications(submit: { attachments = $0.content.attachments.count }, authorize: { true })
        notifications.onDelivery = { _ in accepted.fulfill() }
        notifications.activateAccount(scope: scope); await notifications.enable()
        notifications.deliver(.init(channelID: 93, postID: 1, threadID: nil, title: "Plans", body: "Ann shared a file", sound: false), image: data)
        await fulfillment(of: [accepted], timeout: 2)
        XCTAssertEqual(attachments, 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        let left = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("chat-notification-") }
        XCTAssertTrue(left.isEmpty)
    }

    /// The whole path from a live event to macOS, against a synthetic account.
    func testLiveEventsDeliverNamedNotificationsWithPicturesAndReadingRemovesThem() async throws {
        NotificationServer.reset(image: try png())
        var requests: [UNNotificationRequest] = [], removed: [String] = []
        let notifications = NativeChatNotifications(submit: { requests.append($0) }, remove: { removed += $0 }, authorize: { true }, delivered: {
            requests.map { .init(identifier: $0.identifier, userInfo: $0.content.userInfo, date: Date(timeIntervalSinceNow: -10)) }
        })
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NotificationServer.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        }, notifications: notifications, notificationDefaults: nil)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://notifications.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                         username: "owner", importedFromOfficialApp: false))
        XCTAssertTrue(model.connected, model.error ?? "")
        await model.toggleNotifications(); XCTAssertTrue(model.notificationsEnabled)
        func settle(_ done: () -> Bool) async throws {
            for _ in 0..<300 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(done())
        }
        func receive(_ id: Int, _ channel: Int, _ values: [String: Any]) throws {
            let base: [String: Any] = ["post_id": id, "channel_id": channel, "creator_id": 6, "type": "normal", "message": "Hi @u:10", "create_at": 4000]
            let payload = try JSONDecoder().decode(ChatJSON.self, from: JSONSerialization.data(withJSONObject: ["post": base.merging(values) { $1 }]))
            model.handleLiveEvent(.init(name: "client.notification.create", payload: payload))
        }
        try receive(1, 5, [:]); try await settle { requests.count == 1 }
        try receive(2, 93, [:]); try await settle { requests.count == 2 }
        try receive(3, 5, ["type": "file", "message": "", "file_props": ["name": "plan.png", "is_image": true]]); try await settle { requests.count == 3 }
        XCTAssertEqual(requests.map(\.content.title), ["Plans", "Ann", "Plans"])
        XCTAssertEqual(requests.map(\.content.body), ["Ann: Hi @owner", "Hi @owner", "Ann shared a file: plan.png"])
        XCTAssertEqual(requests.map(\.content.attachments.count), [0, 0, 1])
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(removed.isEmpty, "Unread messages stay in Notification Center")
        NotificationServer.unread = 0
        model.handleLiveEvent(.init(name: "client.channel.view", payload: .object(["channel_id": .integer(5)])))
        try await settle { Set(removed) == Set(requests.map(\.identifier)) }
    }

    /// The message is read elsewhere while its picture is still loading.
    func testAPictureNotificationIsDroppedWhenItsMessageWasReadMeanwhile() async throws {
        NotificationServer.reset(image: try png())
        addTeardownBlock { @MainActor in NotificationServer.reset(image: Data()) }
        var requests: [UNNotificationRequest] = []
        let notifications = NativeChatNotifications(submit: { requests.append($0) }, remove: { _ in }, authorize: { true }, delivered: { [] })
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NotificationServer.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        }, notifications: notifications, notificationDefaults: nil)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://notifications.invalid")!, sid: "synthetic", synoToken: "synthetic"),
                                         username: "owner", importedFromOfficialApp: false))
        await model.toggleNotifications()
        func settle(_ done: () -> Bool) async throws {
            for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(done())
        }
        func unreadThreads() -> Int { model.channels.first { $0.id == 5 }?.unread_thread?["50"] ?? 0 }
        for (id, thread, read) in [(1, 0, true), (2, 50, true), (3, 50, false), (4, 0, false)] {
            NotificationServer.unread = 1; NotificationServer.lastView = 1000; NotificationServer.threads = ["50": 1]
            NotificationServer.holdsImages = true
            let payload = try JSONDecoder().decode(ChatJSON.self, from: JSONSerialization.data(withJSONObject: ["post": [
                "post_id": id, "channel_id": 5, "creator_id": 6, "type": "file", "message": "", "create_at": 4000, "thread_id": thread,
                "file_props": ["name": "plan.png", "is_image": true]] as [String: Any]]))
            model.handleLiveEvent(.init(name: "client.notification.create", payload: payload))
            try await settle { NotificationServer.held != nil && model.channels.contains { $0.id == 5 && $0.unread == 1 } && unreadThreads() == 1 }
            // Reading the conversation settles its own message; the thread stays unread unless it was opened too.
            NotificationServer.unread = read || thread > 0 ? 0 : 1
            NotificationServer.lastView = read || thread > 0 ? 5000 : 1000
            NotificationServer.threads = read && thread > 0 ? [:] : ["50": 1]
            model.handleLiveEvent(.init(name: "client.channel.view", payload: .object(["channel_id": .integer(5)])))
            try await settle { model.channels.contains { $0.id == 5 && $0.unread == NotificationServer.unread } && unreadThreads() == (NotificationServer.threads["50"] ?? 0) }
            requests = []
            NotificationServer.release()
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(requests.count, read ? 0 : 1, "Message \(id)")
        }
    }

    func testSnoozeStatusCombinesPauseAndOvernightQuietHours() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York")), parser = ISO8601DateFormatter()
        func date(_ text: String) throws -> Date { try XCTUnwrap(parser.date(from: text)) }
        func preferences(pause: Date? = nil, quiet: Bool = true) -> ChatNotificationPreferences {
            .init(notification_showmessage: true, notification_browser_active: true, notification_mute: false,
                  snooze: pause.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0, snooze_schedule_enable: quiet,
                  snooze_schedule_start: 64800, snooze_schedule_end: 32400)
        }
        let noon = try date("2026-10-19T16:00:00Z"), evening = try date("2026-10-19T23:00:00Z"), morning = try date("2026-10-20T13:00:00Z")
        XCTAssertNil(preferences().snoozeStatus(at: noon, timeZone: zone))
        XCTAssertEqual(preferences().nextSnoozeChange(after: noon, timeZone: zone), try date("2026-10-19T22:00:00Z"))
        XCTAssertEqual(preferences().snoozeStatus(at: evening, timeZone: zone), .init(until: morning, temporary: false, quietHours: true))
        XCTAssertEqual(preferences().nextSnoozeChange(after: evening, timeZone: zone), morning)
        // A pause that ends during quiet hours does not bring alerts back until the morning.
        XCTAssertEqual(preferences(pause: evening).snoozeStatus(at: noon, timeZone: zone), .init(until: morning, temporary: true, quietHours: false))
        XCTAssertEqual(preferences(pause: evening, quiet: false).snoozeStatus(at: noon, timeZone: zone), .init(until: evening, temporary: true, quietHours: false))
        XCTAssertNil(preferences(pause: evening, quiet: false).snoozeStatus(at: evening, timeZone: zone))
        XCTAssertNil(preferences(pause: evening, quiet: false).nextSnoozeChange(after: evening, timeZone: zone))
        XCTAssertEqual(preferences().snoozeStatus(at: noon, timeZone: nil), .init(until: nil, temporary: false, quietHours: true))
    }
    func testPauseEndsByItselfAtItsBoundary() async throws {
        let state = NativeSnoozeState()
        state.update(.init(notification_showmessage: true, notification_browser_active: true, notification_mute: false,
                           snooze: Int64((Date().timeIntervalSince1970 + 0.3) * 1000)), clock: .init(offset: 0), timeZone: nil)
        XCTAssertNotNil(state.status)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(state.status)
    }
    func testPauseDescriptionsAndDurations() throws {
        let model = try model(), now = Date()
        XCTAssertEqual(model.snoozeDescription(.init(until: nil, temporary: false, quietHours: true)), "Notifications are paused")
        XCTAssertTrue(model.snoozeDescription(.init(until: now, temporary: true, quietHours: true), now: now).hasPrefix("Notifications paused until "))
        XCTAssertTrue(model.snoozeDescription(.init(until: now, temporary: false, quietHours: true), now: now).hasPrefix("Quiet hours until "))
        XCTAssertEqual(NativeSnoozeState.menuMinutes.map(NativeChatPreviewModel.snoozeDuration), ["20 minutes", "1 hour", "2 hours", "4 hours", "8 hours", "24 hours"])
    }
    func testSidebarBellFitsBesideTheAccountAndShowsAPause() async throws {
        _ = NSApplication.shared
        let model = try model(), snooze = model.snooze
        let root = NSHostingView(rootView: HStack(spacing: 10) {
            Text("Synthetic Account").font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            NativeSnoozeMenu(model: model, snooze: snooze) { }
            Image(systemName: "ellipsis").frame(width: 24, height: 28)
        }.padding(16).frame(width: 230).foregroundColor(NativeChatColors.text).background(NativeChatColors.sidebar).environment(\.nativeChatStyle, .dark))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 230, height: 60), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        addTeardownBlock { @MainActor in window.contentView = nil; window.close() }
        func capture() async throws -> Data {
            for _ in 0..<12 { try await Task.sleep(nanoseconds: 15_000_000); root.layoutSubtreeIfNeeded() }
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let ringing = try await capture()
        snooze.update(.init(notification_showmessage: true, notification_browser_active: true, notification_mute: false,
                            snooze: Int64((Date().timeIntervalSince1970 + 3600) * 1000)), clock: .init(offset: 0), timeZone: nil)
        let paused = try await capture()
        XCTAssertNotEqual(ringing, paused); XCTAssertLessThanOrEqual(root.fittingSize.width, 230)
        if let path = ProcessInfo.processInfo.environment["NATIVE_SNOOZE_LAYOUT_EVIDENCE"] {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try ringing.write(to: folder.appendingPathComponent("snooze-off.png")); try paused.write(to: folder.appendingPathComponent("snooze-on.png"))
        }
    }
}

private final class NotificationServer: URLProtocol {
    static var image = Data(), unread = 1, lastView = 1000, threads: [String: Int] = [:]
    static var holdsImages = false, held: (() -> Void)?
    static func reset(image: Data) { self.image = image; unread = 1; lastView = 1000; threads = [:]; holdsImages = false; held = nil }
    static func release() { holdsImages = false; let send = held; held = nil; send?() }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.url?.host == "notifications.invalid" else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        func channel(_ id: Int, _ name: String, _ type: String) -> [String: Any] {
            ["channel_id": id, "name": name, "type": type, "encrypted": false, "unread": Self.unread, "is_joined": true, "last_view_at": Self.lastView, "unread_thread": Self.threads]
        }
        func user(_ id: Int, _ username: String, _ nickname: String) -> [String: Any] {
            ["user_id": id, "username": username, "nickname": nickname, "type": "human", "human_type": "dsm"]
        }
        switch request.url!.lastPathComponent {
        case "SYNO.API.Info":
            let names = ["SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Channel.Member", "SYNO.Chat.User.Preference", "SYNO.Chat.Post", "SYNO.Chat.Post.File"]
            finish(Dictionary(uniqueKeysWithValues: names.map { ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 5, "requestFormat": "JSON"] as [String: Any]) }))
        case "SYNO.Chat.User": finish(["users": [user(10, "owner", "Owner"), user(6, "ann.l", "Ann")]])
        case "SYNO.Chat.Channel": finish(["channels": [channel(5, "Plans", "private"), channel(93, "", "anonymous")]])
        case "SYNO.Chat.Channel.Member": finish(["user_ids": [10, 6]])
        case "SYNO.Chat.User.Preference":
            finish(["preferences": ["notification_showmessage": true, "notification_browser_active": true, "notification_mute": false, "snooze": 0, "snooze_schedule_enable": false]])
        case "SYNO.Chat.Post.File" where Self.holdsImages: Self.held = { self.send(Self.image, type: "image/png") }
        case "SYNO.Chat.Post.File": send(Self.image, type: "image/png")
        case "SYNO.Chat.Post": finish(["posts": []])
        default: finish([:])
        }
    }
    private func finish(_ value: [String: Any]) {
        send(try! JSONSerialization.data(withJSONObject: ["success": true, "data": value]), type: "application/json")
    }
    private func send(_ data: Data, type: String) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
