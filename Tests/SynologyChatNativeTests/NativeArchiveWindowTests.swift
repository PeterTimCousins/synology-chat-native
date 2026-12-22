#if DEBUG
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Archives in their own windows, and what their notices and pictures show.
@MainActor final class NativeArchiveWindowTests: XCTestCase {
    private let server = SessionTestServer()
    private var archived: [[String: Any]] = []
    private var names = ["Team", "Other"]
    private var periods: [[String: Any]] = [NativeArchiveWindowTests.period]
    private var lookups: [[String: String]] = []

    private static let period: [String: Any] = ["archive_id": 6, "post_start": 0, "post_end": 5000, "post_id_start": 1, "post_id_end": 100,
        "props": ["reason": "user_trigger", "trigger_user_id": 10, "channel": ["channel_id": 40, "name": "Team", "purpose": "Plans for the team", "type": "private", "encrypted": false, "unread": 0] as [String: Any]] as [String: Any]]
    private static let laterPeriod = period.merging(["archive_id": 7, "post_id_start": 101, "post_id_end": 200]) { _, new in new }
    private static func message(_ id: Int, _ more: [String: Any] = [:]) -> [String: Any] {
        ["post_id": id, "channel_id": 40, "creator_id": 10, "type": "normal", "message": "Archived message \(id)", "create_at": 1000 + id].merging(more) { _, new in new }
    }
    private static func notice(_ id: Int, _ event: String, target: Int, thread: Int? = nil) -> [String: Any] {
        var props: [String: Any] = ["event": event, "trigger_user_id": 10, "post_id": target]
        if let thread { props["thread_id"] = thread }
        return message(id, ["type": "system", "message": "", "system_props": props])
    }

    private func signIn() async throws -> NativeChatPreviewModel {
        server.extraAPIs = ["SYNO.Chat.Archive", "SYNO.Chat.Post.File"]
        server.respond = { [self] call, fields in
            switch call {
            case "SYNO.Chat.Archive.list_name": return ["channel_names": fields["type"]?.contains("private") == true ? names : []]
            case "SYNO.Chat.Archive.list": return ["archives": fields["channel_name"]?.contains("Team") == true ? periods : []]
            case "SYNO.Chat.Archive.delete":
                periods.removeAll { String($0["archive_id"] as? Int ?? 0) == fields["archive_id"] }
                return [:]
            case "SYNO.Chat.Post.list" where fields["archive_id"] != nil:
                if fields["prev_count"] == "0", fields["next_count"] == "0" {
                    lookups.append(fields)
                    return ["posts": archived.filter { String($0["post_id"] as? Int ?? 0) == fields["post_id"] }]
                }
                return ["posts": archived.filter { ($0["thread_id"] as? Int ?? 0) == 0 && $0["unlisted"] == nil }]
            default: return nil
            }
        }
        let model = server.model()
        await server.connect(model)
        XCTAssertTrue(model.connected, model.error ?? "Not connected")
        addTeardownBlock { @MainActor in model.signOutLocally(); SessionTestProtocol.server = nil }
        return model
    }
    private func archive() throws -> ChatArchive { try decode(Self.period) }
    private func decode<T: Decodable>(_ value: [String: Any]) throws -> T { try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value)) }

    // MARK: Windows

    func testOneWindowIsReusedForEachConversationAndNoneIsRestoredAtLaunch() async throws {
        let model = try await signIn(), windows = model.archiveWindows
        let browser = windows.window(for: .browser, model: model), team = windows.window(for: .conversation(.private, "Team"), model: model)
        XCTAssertTrue(windows.window(for: .browser, model: model) === browser)
        XCTAssertTrue(windows.window(for: .conversation(.private, "Team"), model: model) === team)
        XCTAssertFalse(windows.window(for: .conversation(.private, "Other"), model: model) === team)
        XCTAssertEqual(windows.open.count, 3)
        XCTAssertEqual(browser.window?.title, "Archive history"); XCTAssertEqual(team.window?.title, "Team")
        XCTAssertTrue(windows.open.values.allSatisfy { $0.window?.isRestorable == false && $0.window?.styleMask.contains([.resizable, .closable]) == true })
        team.close()
        XCTAssertNil(windows.open[.conversation(.private, "Team")]); XCTAssertNil(team.window?.contentView); XCTAssertEqual(windows.open.count, 2)
        XCTAssertFalse(windows.window(for: .conversation(.private, "Team"), model: model) === team)
    }
    func testSigningOutClosesEveryArchiveWindow() async throws {
        let model = try await signIn()
        let browser = model.archiveWindows.window(for: .browser, model: model), team = model.archiveWindows.window(for: .conversation(.private, "Team"), model: model)
        model.signOutLocally()
        XCTAssertTrue(model.archiveWindows.open.isEmpty)
        for viewer in [browser, team] { XCTAssertFalse(viewer.window?.isVisible == true); XCTAssertNil(viewer.window?.contentView) }
        model.showArchives(); XCTAssertTrue(model.archiveWindows.open.isEmpty, "Nothing opens without an account")
    }
    func testAnArchiveWindowLeavesTheConversationReadableAndUsable() async throws {
        let model = try await signIn()
        let screen = Screen(NativeArchivesView(model: model, window: .browser), width: 940, height: 650)
        defer { screen.close() }
        try await screen.wait("The archive list did not load") { screen.shows("Team") }
        XCTAssertFalse(model.conversationLibraryVisible, "An archive window must not count as covering the conversation")
        XCTAssertFalse(screen.shows("Close archive history")); XCTAssertTrue(screen.shows("Open in new window"))
    }
    func testAConversationWindowOpensItsPeriodsAndKeepsItsPlaceWhileReconnecting() async throws {
        archived = [Self.message(20)]
        let model = try await signIn()
        try await server.wait("Live updates did not start") { model.liveStatus == .live }
        let deletion = "Delete " + model.archivePeriodPresentation(try archive()).label
        let screen = Screen(NativeArchivesView(model: model, window: .conversation(.private, "Team")), width: 720, height: 560)
        defer { screen.close() }
        try await screen.wait("The period did not load") { screen.shows("Plans for the team") }
        XCTAssertFalse(screen.shows("Archive category")); XCTAssertFalse(screen.shows("Find archived conversation"))
        try await screen.press { $0.hasPrefix("Open Archive 6") || $0.contains("Archive 6") && $0.hasPrefix("Open ") }
        try await screen.wait("The archived message did not load") { screen.shows("Archived message 20") }
        model.liveStatus = .reconnecting
        try await screen.wait("Reconnecting was not explained") { screen.shows("Reconnecting…") }
        XCTAssertTrue(screen.shows("Archived message 20")); XCTAssertEqual(screen.isEnabled(deletion), false)
        server.unreachable = true
        try await screen.press { $0 == "Refresh archive history" }
        try await screen.wait("The failed refresh was not explained") { screen.shows("Could not load archive history. Refresh and try again.") }
        XCTAssertTrue(screen.shows("Archived message 20"), "Refreshing without a connection must not lose the messages")
        server.unreachable = false; model.liveStatus = .live
        try await screen.wait("Deletion stayed off") { screen.isEnabled(deletion) == true }
        XCTAssertTrue(screen.shows("Archived message 20"), "The reader keeps its place")
    }
    func testArchivesCanBeReadWhileLiveUpdatesCannotConnect() async throws {
        archived = [Self.message(20)]; server.greeting = []
        let model = try await signIn()
        try await server.wait("Live updates were not tried") { model.liveStatus == .connecting }
        let deletion = "Delete " + model.archivePeriodPresentation(try archive()).label
        let screen = Screen(NativeArchivesView(model: model, window: .browser), width: 940, height: 650)
        defer { screen.close() }
        try await screen.wait("The list did not load") { screen.isEnabled("Team") == true }
        XCTAssertTrue(screen.shows("Reconnecting…"))
        try await screen.press { $0 == "Team" }
        try await screen.wait("The period could not be opened") { screen.controls { $0.hasPrefix("Open Archive 6") }.first?.isAccessibilityEnabled?() == true }
        try await screen.press { $0.hasPrefix("Open Archive 6") }
        try await screen.wait("The archived message did not load") { screen.shows("Archived message 20") }
        for label in ["Refresh archive history", "Search & collections", "Load earlier archived messages"] { XCTAssertEqual(screen.isEnabled(label), true, label) }
        XCTAssertEqual(screen.isEnabled(deletion), false, "Nothing is deleted without a live connection")
    }
    func testADeletedPeriodDisappearsFromEveryOtherOpenArchiveWindow() async throws {
        archived = [Self.message(20)]; periods = [Self.period, Self.laterPeriod]
        let model = try await signIn()
        try await server.wait("Live updates did not start") { model.liveStatus == .live }
        let team = Screen(NativeArchivesView(model: model, window: .conversation(.private, "Team")), width: 720, height: 560)
        let browser = Screen(NativeArchivesView(model: model, window: .browser), width: 940, height: 650)
        defer { team.close(); browser.close() }
        try await browser.wait("The list did not load") { browser.isEnabled("Team") == true }
        try await browser.press { $0 == "Team" }
        for screen in [team, browser] {
            try await screen.wait("The periods did not load") { screen.controls { $0.hasPrefix("Open Archive 6") }.first?.isAccessibilityEnabled?() == true }
            try await screen.press { $0.hasPrefix("Open Archive 6") }
            try await screen.wait("The archived message did not load") { screen.shows("Archived message 20") }
        }
        try await model.deleteArchive(model.prepareArchiveDeletion(archive(), kind: .private, name: "Team"))
        XCTAssertTrue(model.archiveDeletions.pending.isEmpty)
        for screen in [team, browser] {
            try await screen.wait("A deleted message stayed on screen") { !screen.shows("Archived message 20") }
            try await screen.wait("The list was not refreshed") { screen.texts.contains { $0.hasPrefix("Open Archive 7") } && !screen.texts.contains { $0.hasPrefix("Open Archive 6") } }
        }
        XCTAssertEqual(server.calls.filter { $0 == "SYNO.Chat.Archive.delete" }.count, 1)
    }
    func testDeletingTheLastPeriodClosesTheConversationWindow() async throws {
        let model = try await signIn(), target = NativeArchiveWindowTarget.conversation(.private, "Team")
        try await server.wait("Live updates did not start") { model.liveStatus == .live }
        let screen = try Screen(model.archiveWindows.window(for: target, model: model))
        try await screen.wait("The period did not load") { screen.shows("Plans for the team") }
        try await model.deleteArchive(model.prepareArchiveDeletion(archive(), kind: .private, name: "Team"))
        try await server.wait("The window stayed open") { model.archiveWindows.open[target] == nil }
    }
    func testReconnectingClearsAPeriodThatWasRemovedElsewhereAndKeepsAnyOther() async throws {
        archived = [Self.message(20)]; periods = [Self.period, Self.laterPeriod]
        let model = try await signIn()
        try await server.wait("Live updates did not start") { model.liveStatus == .live }
        let screen = Screen(NativeArchivesView(model: model, window: .conversation(.private, "Team")), width: 720, height: 560)
        defer { screen.close() }
        try await screen.wait("The periods did not load") { screen.controls { $0.hasPrefix("Open Archive 6") }.first?.isAccessibilityEnabled?() == true }
        try await screen.press { $0.hasPrefix("Open Archive 6") }
        try await screen.wait("The archived message did not load") { screen.shows("Archived message 20") }
        let lists = { self.server.calls.filter { $0 == "SYNO.Chat.Archive.list" }.count }, before = lists()
        model.resyncAfterConnection()
        try await screen.wait("The period was not checked") { lists() == before + 1 }
        try await server.settle()
        XCTAssertTrue(screen.shows("Archived message 20"), "The reader keeps its place")
        server.unreachable = true; model.resyncAfterConnection(); try await server.settle()
        XCTAssertTrue(screen.shows("Archived message 20"), "A failed check says nothing about the archive")
        server.unreachable = false; periods = [Self.laterPeriod]; model.resyncAfterConnection()
        try await screen.wait("A removed period stayed on screen") { !screen.shows("Archived message 20") && screen.texts.contains { $0.hasPrefix("Open Archive 7") } }
        XCTAssertFalse(screen.texts.contains { $0.hasPrefix("Open Archive 6") })
    }
    func testBrowsingFromAReceiptAddsTheNewPeriodToAWindowThatIsAlreadyOpen() async throws {
        archived = [Self.message(20)]
        let model = try await signIn()
        try await server.wait("Live updates did not start") { model.liveStatus == .live }
        let viewer = model.archiveWindows.window(for: .conversation(.private, "Team"), model: model), screen = try Screen(viewer)
        try await screen.wait("The period did not load") { screen.controls { $0.hasPrefix("Open Archive 6") }.first?.isAccessibilityEnabled?() == true }
        try await screen.press { $0.hasPrefix("Open Archive 6") }
        try await screen.wait("The archived message did not load") { screen.shows("Archived message 20") }
        periods.append(Self.laterPeriod)
        model.showArchives(for: try decode(Self.laterPeriod))
        XCTAssertTrue(model.archiveWindows.open[.conversation(.private, "Team")] === viewer)
        try await server.settle()
        XCTAssertTrue(screen.shows("Archived message 20"), "The reader keeps its place")
        try await screen.press { $0 == "Back to archive periods" }
        try await screen.wait("The new archive is missing") { screen.texts.contains { $0.hasPrefix("Open Archive 7") } }
    }
    func testAConversationWindowClosesWhenItsArchiveIsGone() async throws {
        let model = try await signIn(), target = NativeArchiveWindowTarget.conversation(.private, "Team")
        try await server.wait("Live updates did not start") { model.liveStatus == .live }
        let viewer = model.archiveWindows.window(for: target, model: model), window = try XCTUnwrap(viewer.window)
        let host = try XCTUnwrap(window.contentView as? NSHostingView<AnyView>)
        host.rootView = AnyView(host.rootView.environment(\.accessibilityEnabled, true))
        window.alphaValue = 0; window.orderBack(nil)
        let refreshes = { self.server.calls.filter { $0 == "SYNO.Chat.Archive.list" }.count }
        try await server.wait("The window did not load its periods") { window.contentView?.layoutSubtreeIfNeeded(); return refreshes() == 1 }
        try await server.settle()
        XCTAssertNotNil(model.archiveWindows.open[target])
        names = ["Other"]
        let refresh = try XCTUnwrap(Screen.elements(in: window).first { Screen.names($0).contains("Refresh archive history") })
        _ = refresh.accessibilityPerformPress?()
        try await server.wait("The window stayed open") { model.archiveWindows.open[target] == nil }
    }
    func testAReceiptOpensItsOwnChannelAndAConversationReceiptOpensTheList() async throws {
        let model = try await signIn()
        XCTAssertEqual(model.archiveWindowTitle(.conversation(.anonymous, "10,99")), "Synthetic, User 99")
        XCTAssertEqual(NativeChatPreviewModel.archiveTarget(for: try archive()), .conversation(.private, "Team"))
        var record = Self.period, props = record["props"] as! [String: Any], channel = props["channel"] as! [String: Any]
        channel["type"] = "anonymous"; props["channel"] = channel; record["props"] = props
        XCTAssertEqual(NativeChatPreviewModel.archiveTarget(for: try decode(record)), .browser)
    }
    func testLockingClearsEncryptedContentButKeepsTheWindow() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel()
        defer { model.signOutLocally() }
        try model.unlockEncryption(password: NativeEncryptedArchiveUIFixture.syntheticPassword)
        let screen = Screen(NativeArchivesView(model: model, window: .conversation(.private, "Synthetic encrypted archive")), width: 720, height: 620)
        defer { screen.close() }
        try await screen.wait("The period did not load") { screen.texts.contains { $0.hasPrefix("Open Archive 600") } }
        try await screen.press { $0.contains("Archive 600") && $0.hasPrefix("Open ") }
        try await screen.wait("The picture did not load") { screen.shows("Image attachment: Synthetic encrypted image.png") }
        _ = try screen.evidence("archive-window-encrypted")
        XCTAssertTrue(screen.shows("Synthetic archived root — café 👋"))
        model.lockEncryption(reload: false)
        try await screen.wait("Encrypted content stayed on screen") { !screen.shows("Synthetic archived root — café 👋") && !screen.shows("Image attachment: Synthetic encrypted image.png") }
        XCTAssertTrue(screen.texts.contains { $0.hasPrefix("Open Archive 600") }, "The list of periods stays")
    }

    // MARK: Notices

    func testNoticesQuoteTheirSourceFromTheScreenOrTheSameArchive() async throws {
        archived = [Self.message(5, ["unlisted": true, "message": "Pinned long ago"]), Self.message(20, ["comment_count": 1]),
                    Self.message(21, ["thread_id": 20, "message": "The reply itself"]),
                    Self.notice(30, "post.pin", target: 20), Self.notice(31, "post.pin", target: 5),
                    Self.notice(32, "comment.create", target: 21, thread: 20), Self.notice(33, "post.pin", target: 400), Self.notice(34, "post.vote.close", target: 60)]
        let model = try await signIn(), source = try archive()
        let posts: [ChatPost] = try archived.filter { $0["unlisted"] == nil && ($0["thread_id"] as? Int ?? 0) == 0 }.map(decode)
        var opened: [Int64] = []
        let view = VStack(alignment: .leading, spacing: 16) {
            ForEach(posts.filter { $0.type == "system" }) { post in
                NativeArchivedNotice(notice: post, archive: source, model: model, loaded: posts) { opened.append($0.post.id) }
            }
        }.padding(20).frame(width: 520, alignment: .topLeading).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text)
        let screen = Screen(view, width: 560, height: 640)
        defer { screen.close() }
        try await screen.wait("The sources did not load") { screen.shows("Pinned long ago") && screen.shows("The reply itself") && screen.shows("This poll is no longer available.") }
        XCTAssertTrue(screen.shows("Archived message 20")); XCTAssertTrue(screen.shows("This pinned message is no longer available."))
        XCTAssertTrue(screen.shows("Synthetic replied in a thread."))
        XCTAssertEqual(Set(lookups.compactMap { $0["post_id"] }), ["5", "21", "60"], "Nothing is asked for a message on screen or outside the period")
        XCTAssertEqual(lookups.first { $0["post_id"] == "21" }?["thread_id"], "20"); XCTAssertTrue(lookups.allSatisfy { $0["archive_id"] == "6" && $0["channel_id"] == "40" })
        for button in screen.controls("Show message") { _ = button.accessibilityPerformPress?() }
        XCTAssertEqual(Set(opened), [20, 5, 21])
        _ = try screen.evidence("archived-notices")
    }
    func testPollNoticeQuotesTheArchivedPollAndADeletedSourceIsNotQuoted() async throws {
        let vote: [String: Any] = ["vote": ["state": "open", "options": ["anonymous": false, "multiple": false, "add_option": false, "expire_at": 0] as [String: Any], "choices": [["id": "1", "text": "Tuesday", "count": 1, "voters": [10]] as [String: Any]]] as [String: Any]]
        archived = [Self.message(60, ["type": "vote", "message": "Which day?", "props": vote]), Self.message(61, ["delete_at": 1500])]
        let model = try await signIn(), source = try archive()
        let poll = try await model.archivedNoticeSource(.init(kind: .poll, channelID: 40, postID: 60, threadID: nil), archive: source)
        XCTAssertEqual(poll?.id, 60)
        let wrongKind = try await model.archivedNoticeSource(.init(kind: .poll, channelID: 40, postID: 61, threadID: nil), archive: source); XCTAssertNil(wrongKind)
        let deleted = try await model.archivedNoticeSource(.init(kind: .pin, channelID: 40, postID: 61, threadID: nil), archive: source); XCTAssertNil(deleted)
        let other = try await model.archivedNoticeSource(.init(kind: .pin, channelID: 41, postID: 60, threadID: nil), archive: source); XCTAssertNil(other)
        server.unreachable = true
        do { _ = try await model.archivedNoticeSource(.init(kind: .pin, channelID: 40, postID: 5, threadID: nil), archive: source); XCTFail("A lost connection is not a missing message") } catch { }
    }
    func testAnotherAccountNeverReceivesAnEarlierLookup() async throws {
        archived = [Self.message(20)]
        let model = try await signIn(), source = try archive()
        model.signOutLocally()
        do { _ = try await model.archivedNoticeSource(.init(kind: .pin, channelID: 40, postID: 20, threadID: nil), archive: source); XCTFail("Read after signing out") } catch { }
        XCTAssertTrue(lookups.isEmpty)
    }

    // MARK: Search

    func testSearchShowsPicturesAndOpensThemInPlace() async throws {
        let model = try await NativeEncryptedArchiveUIFixture.makeModel()
        defer { model.signOutLocally() }
        let name = "Synthetic encrypted archive", scopes = try await model.loadArchives(kind: .private, name: name)
        try model.unlockEncryption(password: NativeEncryptedArchiveUIFixture.syntheticPassword)
        var opened: ChatArchiveMatch?
        let screen = Screen(NativeArchiveSearchView(model: model, kind: .private, name: name, scopes: scopes, onOpen: { opened = $0 }), width: 800, height: 620)
        defer { screen.close() }
        try await screen.wait("The picture did not load") { screen.shows("Image attachment: Synthetic encrypted image.png") }
        _ = try screen.evidence("archive-search-picture")
        try await screen.press { $0 == "View image: Synthetic encrypted image.png" }
        try await screen.wait("The viewer did not open") { screen.shows("Archived attachment") }
        XCTAssertNil(opened)
    }
    func testFailedPictureLeavesTheFileButton() async throws {
        let file: [String: Any] = Self.message(20, ["type": "file", "file_props": ["name": "Broken picture.png", "size": 900, "is_image": true] as [String: Any]])
        archived = [file]
        let model = try await signIn()
        let screen = Screen(NativeArchivesView(model: model, fixtureName: "Team", fixtureMatch: .init(archive: try archive(), post: try decode(file))), width: 940, height: 650)
        defer { screen.close() }
        try await screen.wait("The file button is missing") { screen.shows("Open archived attachment Broken picture.png") }
        try await screen.wait("A picture that cannot load stayed as a placeholder") { !screen.shows("View image: Broken picture.png") }
        XCTAssertTrue(screen.shows("Open archived attachment Broken picture.png"))
    }
    func testAPictureThatFailedIsRequestedAgainAfterReconnecting() async throws {
        archived = [Self.message(20, ["type": "file", "file_props": ["name": "Plan.png", "size": 900, "is_image": true] as [String: Any]])]
        let model = try await signIn()
        try await server.wait("Live updates did not start") { model.liveStatus == .live }
        let screen = Screen(NativeArchivesView(model: model, window: .conversation(.private, "Team")), width: 720, height: 560)
        defer { screen.close() }
        try await screen.wait("The period did not load") { screen.controls { $0.hasPrefix("Open Archive 6") }.first?.isAccessibilityEnabled?() == true }
        try await screen.press { $0.hasPrefix("Open Archive 6") }
        let reads = { self.server.calls.filter { $0 == "SYNO.Chat.Post.File.thumbnail" }.count }
        try await screen.wait("The picture was not requested") { reads() == 1 && !screen.shows("View image: Plan.png") }
        model.resyncAfterConnection()
        try await screen.wait("The picture was not requested again") { reads() == 2 }
    }
}

/// An invisible window read through accessibility.
@MainActor private final class Screen {
    let window: NSWindow
    init<V: View>(_ view: V, width: CGFloat, height: CGFloat) {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0
        window.contentView = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true)); window.orderBack(nil)
    }
    /// Reads an archive window of the app without showing it.
    init(_ viewer: NativeArchiveWindow) throws {
        window = try XCTUnwrap(viewer.window)
        let host = try XCTUnwrap(window.contentView as? NSHostingView<AnyView>)
        host.rootView = AnyView(host.rootView.environment(\.accessibilityEnabled, true))
        window.alphaValue = 0; window.setFrameOrigin(NSPoint(x: -20000, y: -20000)); window.orderBack(nil)
    }
    func close() {
        while let sheet = window.attachedSheet { window.endSheet(sheet); sheet.orderOut(nil) }
        window.orderOut(nil); window.contentView = nil; window.close()
    }
    static func elements(in window: NSWindow) -> [AnyObject] { window.contentView.map(AccessibilityReader.elements) ?? [] }
    static func names(_ item: AnyObject) -> [String] { AccessibilityReader.names(item) }
    private var elements: [AnyObject] { window.attachedSheet?.alphaValue = 0; return Self.elements(in: window.attachedSheet ?? window) }
    func shows(_ text: String) -> Bool { elements.contains { Self.names($0).contains(text) } }
    var texts: [String] { elements.flatMap(Self.names) }
    func controls(_ label: String) -> [AnyObject] { controls { $0 == label } }
    func controls(_ matches: (String) -> Bool) -> [AnyObject] { elements.filter { [.button, .link].contains($0.accessibilityRole?()) && Self.names($0).contains(where: matches) } }
    func isEnabled(_ label: String) -> Bool? { controls(label).first?.isAccessibilityEnabled?() }
    func press(_ matches: (String) -> Bool) async throws {
        let target = try XCTUnwrap(elements.first { $0.accessibilityRole?() == .button && Self.names($0).contains(where: matches) }, "No such button in \(elements.flatMap(Self.names))")
        _ = target.accessibilityPerformPress?(); await Task.yield()
    }
    func wait(_ problem: String, until ready: () -> Bool) async throws {
        for _ in 0..<200 { window.contentView?.layoutSubtreeIfNeeded(); if ready() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail(problem + ": \(elements.flatMap(Self.names))")
    }
    func evidence(_ name: String) throws -> NSBitmapImageRep {
        let host = try XCTUnwrap(window.contentView); host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
        if let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] {
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        return image
    }
}
#endif
