import AppKit
import SwiftUI
import XCTest
@testable import SynologyChatNative

/// Windows, menus, keyboard focus, settings pages and forms.
@MainActor final class SwarmWindowTests: XCTestCase {
    private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
    private struct Failure: LocalizedError { var errorDescription: String? { "No answer" } }
    private var server = SessionTestServer()

    private func model() async throws -> NativeChatPreviewModel {
        server = SessionTestServer()
        server.users = [["user_id": 10, "username": "sam", "nickname": "Sam", "type": "human", "human_type": "dsm"],
                        ["user_id": 11, "username": "ann", "nickname": "Ann", "type": "human", "human_type": "dsm"]]
        server.channels = [SessionTestServer.channel(23, more: ["name": "design-review"]), SessionTestServer.channel(24, more: ["name": "release-planning"]),
                           SessionTestServer.channel(25, more: ["name": "release-notes"])]
        server.extraAPIs = ["SYNO.Chat.User.Preference"]
        server.members = [23: [10, 11], 24: [10, 11], 25: [10, 11]]
        server.posts[23] = [SessionTestServer.post(4, in: 23, replies: 1), SessionTestServer.post(1, in: 23, replies: 1)]
        for method in ["enter", "leave", "view"] { server.answers["SYNO.Chat.Channel." + method] = { _ in [:] } }
        server.answers["SYNO.Chat.Post.list"] = { fields in
            switch fields["thread_id"] {
            case "1": return ["posts": [SessionTestServer.post(3, in: 23, thread: 1), SessionTestServer.post(1, in: 23, replies: 1)]]
            case "4": return ["posts": [SessionTestServer.post(5, in: 23, thread: 4), SessionTestServer.post(4, in: 23, replies: 1)]]
            default: return nil
            }
        }
        let model = server.model()
        addTeardownBlock { @MainActor in model.signOutLocally() }
        await server.connect(model)
        try await server.wait("live") { model.liveStatus == .live }
        model.selection = 23; model.loadSelection(); await model.historyTask?.value
        return model
    }
    private func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func editor(_ label: String, in window: NSWindow) -> NativeComposerText.ComposerTextView? {
        views(NativeComposerText.ComposerTextView.self, in: window.contentView).first { $0.accessibilityLabel()?.hasPrefix(label) == true }
    }
    private func settle(_ window: NSWindow, _ rounds: Int = 14) async throws {
        for _ in 0..<rounds { window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
    }
    private func show(_ view: some View, width: CGFloat = 1120, height: CGFloat = 730) async throws -> NSWindow {
        let window = KeyWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = NSHostingView(rootView: view); window.orderBack(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil; window.close() }
        try await settle(window)
        return window
    }
    private func mount(_ model: NativeChatPreviewModel) async throws -> NSWindow {
        try await show(NativeChatPreviewView(model: model, appearancePreferences: .init(defaults: nil)).usingNativeMessageViewport())
    }
    private func press(_ characters: String, _ code: UInt16, in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
    }
    private let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)

    // MARK: Quit and the Dock

    func testASheetDoesNotKeepMacOSFromQuittingTheApp() async throws {
        NativeApplicationQuit.allowQuittingWithSheets()
        let parent = try await show(Color.clear, width: 300, height: 300)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false; sheet.alphaValue = 0
        XCTAssertTrue(sheet.preventsApplicationTerminationWhenModal)
        parent.beginSheet(sheet, completionHandler: nil); defer { parent.endSheet(sheet) }
        for _ in 0..<20 where sheet.preventsApplicationTerminationWhenModal { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(sheet.preventsApplicationTerminationWhenModal)
        XCTAssertFalse(NativeChatPreviewWindowController.acceptsDockCommand(parent), "A command does not open a second sheet")
    }

    func testTheDockMenuDoesNotNeedAWindowThatHasTheKeyboard() async throws {
        let window = try await show(Color.clear, width: 300, height: 300)
        XCTAssertFalse(NSApp.keyWindow === window)
        XCTAssertTrue(NativeChatPreviewWindowController.acceptsDockCommand(window))
        XCTAssertFalse(NativeChatPreviewWindowController.acceptsDockCommand(nil))
    }

    // MARK: Search above the conversations

    func testTheSidebarSearchFollowsTheKeyboard() async throws {
        let model = try await model(), window = try await mount(model)
        await model.openThread(try XCTUnwrap(model.posts.first { $0.id == 1 })); try await settle(window)
        let field = try XCTUnwrap(views(NativeSidebarSearchField.Field.self, in: window.contentView).first)
        XCTAssertTrue(window.makeFirstResponder(field)); try await settle(window)
        func type(_ text: String) async throws {
            try XCTUnwrap(field.currentEditor() as? NSTextView).insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle(window)
        }
        try await type("release")
        // Escape clears the text first, and does not close the thread beside it.
        try press("\u{1b}", 53, in: window); try await settle(window)
        XCTAssertEqual(field.stringValue, ""); XCTAssertNotNil(model.threadRoot); XCTAssertNotNil(field.currentEditor())
        try await type("release")
        let results = model.sidebarSections(query: "release").flatMap(\.channels).map(\.id)
        XCTAssertEqual(Set(results), [24, 25])
        try press(down, 125, in: window); try await settle(window, 4)
        try press("\r", 36, in: window); try await settle(window)
        XCTAssertEqual(model.selection, results[1]); XCTAssertEqual(field.stringValue, "")
        XCTAssertTrue(window.firstResponder === editor("Message to", in: window), "The opened conversation takes the keyboard")
        XCTAssertTrue(window.makeFirstResponder(field)); try await settle(window)
        try press("\u{1b}", 53, in: window); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor("Message to", in: window), "Escape in an empty search goes back to the message")
    }

    func testTheHighlightedSearchResultStaysInTheList() {
        XCTAssertEqual(NativeSidebarSearch.highlighted(nil, in: [3, 4, 5]), 3)
        XCTAssertEqual(NativeSidebarSearch.highlighted(9, in: [3, 4, 5]), 3, "A result that is gone")
        XCTAssertEqual(NativeSidebarSearch.moved(nil, by: 1, in: [3, 4, 5]), 4)
        XCTAssertEqual(NativeSidebarSearch.moved(5, by: 1, in: [3, 4, 5]), 5)
        XCTAssertEqual(NativeSidebarSearch.moved(3, by: -1, in: [3, 4, 5]), 3)
        XCTAssertNil(NativeSidebarSearch.moved(nil, by: 1, in: []))
    }

    // MARK: Threads

    func testAThreadTakesTheKeyboardWhileAMessageIsBeingSentAndWhenAskedForAgain() async throws {
        let model = try await model(), window = try await mount(model)
        let main = try XCTUnwrap(editor("Message to", in: window)), first = try XCTUnwrap(model.posts.first { $0.id == 1 })
        XCTAssertTrue(window.makeFirstResponder(main)); try await settle(window)
        model.sending = true
        await model.openThread(first); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor("Reply", in: window), "The next words belong to the thread")
        model.sending = false
        XCTAssertTrue(window.makeFirstResponder(main)); try await settle(window)
        await model.openThread(first, preservingPendingNavigation: true); try await settle(window)
        XCTAssertTrue(window.firstResponder === main, "A refresh does not move the keyboard")
        await model.openThread(first); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor("Reply", in: window), "Reply in thread was chosen for the open thread")
        XCTAssertTrue(window.makeFirstResponder(main)); try await settle(window)
        model.liveStatus = .reconnecting
        await model.openThread(first); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor("Reply", in: window), "A short break in the connection makes no difference")
    }

    func testBackForgetsConversationsThatCannotBeOpened() async throws {
        let model = try await model()
        model.selection = 24; model.selection = 23
        XCTAssertTrue(model.canPerform(.back))
        model.channels.removeAll { $0.id == 24 }
        model.visit(-1)
        XCTAssertEqual(model.selection, 23); XCTAssertFalse(model.canPerform(.back))
    }

    // MARK: Settings

    private func settle<S, V>(_ setting: NativeAccountSetting<S, V>) async { while setting.busy { await setting.task?.value; await Task.yield() } }

    func testAChoiceMadeDuringARefreshIsSaved() async {
        var stored = 1, saves: [Int] = []
        let setting = NativeAccountSetting<Int, Int> { $0 }
        setting.start(load: { await Task.yield(); return stored }, save: { _, new in saves.append(new); stored = new; return new })
        await settle(setting)
        setting.refresh(); setting.set(2)
        XCTAssertTrue(setting.busy)
        await settle(setting)
        XCTAssertEqual(saves, [2]); XCTAssertEqual(setting.value, 2); XCTAssertNil(setting.failure)
        // Closing the page in the middle does not lose it either.
        setting.refresh(); setting.set(3); setting.stop()
        await settle(setting)
        XCTAssertEqual(saves, [2, 3])
    }

    func testAChoiceMadeWhileAnotherFailsIsTriedByItself() async {
        var stored = 1, attempts: [Int] = []
        let setting = NativeAccountSetting<Int, Int> { $0 }
        setting.start(load: { stored }, save: { _, new in
            attempts.append(new); await Task.yield()
            if new == 2 { throw Failure() }
            stored = new; return new
        })
        await settle(setting)
        setting.set(2); setting.set(3)
        await settle(setting)
        XCTAssertEqual(attempts, [2, 3]); XCTAssertEqual(setting.value, 3); XCTAssertNil(setting.failure)
        setting.set(2); await settle(setting)
        XCTAssertEqual(attempts, [2, 3, 2], "A failed change is not repeated"); XCTAssertEqual(setting.value, 3); XCTAssertEqual(setting.failure, "No answer")
    }

    func testAChangeThatFailsAfterClosingSettingsIsReported() async {
        var told: [String] = []
        let setting = NativeAccountSetting<Int, Int> { $0 }
        setting.start(load: { 1 }, save: { _, _ in await Task.yield(); throw Failure() }, unseen: { told.append($0) })
        await settle(setting)
        setting.set(2); await settle(setting)
        XCTAssertEqual(told, [], "The page shows it")
        setting.set(3); setting.stop(); await settle(setting)
        XCTAssertEqual(told, ["No answer"])
    }

    func testReopenedSettingsWaitForTheSaveOfTheClosedOnes() async throws {
        let model = try await model()
        var held = true
        server.holds = { call, _ in held && call == "SYNO.Chat.User.Preference.get" }
        server.answers["SYNO.Chat.User.Preference.get"] = { _ in ["preferences": ["prefer_user_name_format": "nickname"]] }
        let first = Task { try await model.loadNameSettings() }
        try await server.wait("busy") { model.nameSettingsBusy }
        let second = Task { try await model.loadNameSettings() }
        try await Task.sleep(nanoseconds: 80_000_000)
        held = false
        _ = try await first.value; _ = try await second.value
        XCTAssertFalse(model.nameSettingsBusy)
    }

    func testUnfinishedQuietHoursDoNotHoldBackOtherSettings() throws {
        let settings = try JSONDecoder().decode(ChatNotificationSettings.self, from: Data(#"{"notification_showmessage":true,"notification_browser_active":true,"notification_mute":false,"snooze":0,"snooze_schedule_enable":true,"snooze_schedule_start":64800,"snooze_schedule_end":32400}"#.utf8))
        let original = ChatNotificationSettingsSnapshot(settings: settings, clock: .init(offset: 0), timeZone: .current, accountGeneration: 1)
        typealias Page = NativeNotificationSettingsView
        var saved = ChatNotificationSettingsDraft(settings)
        let held = Page.schedule(held: nil, saved: saved, original: original) { $0.end = $0.start }
        XCTAssertNotNil(Page.problem(original, held))
        saved.mute = true
        XCTAssertNil(Page.problem(original, saved), "The sound can be saved meanwhile")
        let finished = Page.schedule(held: held, saved: saved, original: original) { $0.end = 28800 }
        XCTAssertNil(Page.problem(original, finished)); XCTAssertTrue(finished.mute); XCTAssertEqual(finished.start, 64800); XCTAssertEqual(finished.end, 28800)
        let off = Page.schedule(held: held, saved: saved, original: original) { $0.scheduleEnabled = false }
        XCTAssertNil(Page.problem(original, off)); XCTAssertEqual(off.end, 32400)
    }

    // MARK: Calendar

    private func calendar() throws -> ChatCalendar {
        try JSONDecoder().decode(ChatCalendar.self, from: Data(#"{"cal_id":"a","original_cal_id":"b","cal_displayname":"Work","original_ug_name":"sam","cal_privilege":"RW","cal_type":"event","cal_public_sharing_id":""}"#.utf8))
    }
    func testTheEventFormKeepsTheLengthAndNamesWhatIsMissing() throws {
        let calendar = try calendar(), start = Date(timeIntervalSince1970: 1_900_000_000), day: TimeInterval = 86400
        var draft = ChatCalendarDraft(calendarID: "a", title: "Review", start: start, end: start.addingTimeInterval(5400), allDay: false, timeZoneID: "Europe/Amsterdam")
        XCTAssertNil(draft.problem(in: calendar))
        draft.moveStart(to: start.addingTimeInterval(3 * day))
        XCTAssertEqual(draft.end.timeIntervalSince(draft.start), 5400)
        draft.end = draft.start
        XCTAssertEqual(draft.problem(in: calendar), "The end must be after the start.")
        draft.setAllDay(true); XCTAssertNil(draft.problem(in: calendar), "One day")
        draft.end = draft.start.addingTimeInterval(-day)
        XCTAssertEqual(draft.problem(in: calendar), "The last day cannot be before the first day.")
        draft.end = draft.start; draft.setAllDay(false)
        XCTAssertNil(draft.problem(in: calendar), "An event with times gets an hour")
        draft.title = "  "; XCTAssertEqual(draft.problem(in: calendar), "Give the event a title.")
        draft.title = String(repeating: "a", count: 1001); XCTAssertEqual(draft.problem(in: calendar), "The title is too long. Use up to 1,000 characters.")
    }

    func testALongMessageKeepsAllItsTextInTheNotes() {
        let message = String(repeating: "👩‍👩‍👧 plan ", count: 200), text = ChatCalendarDraft.titleAndNotes(from: message)
        XCTAssertLessThanOrEqual(text.title.utf16.count, 1000); XCTAssertTrue(message.hasPrefix(text.title)); XCTAssertEqual(text.notes, message)
        XCTAssertEqual(ChatCalendarDraft.titleAndNotes(from: "Lunch").title, "Lunch"); XCTAssertEqual(ChatCalendarDraft.titleAndNotes(from: "Lunch").notes, "")
    }

    func testADayWithoutATimeStaysThatDayInTheCalendarsTimeZone() throws {
        var here = Calendar(identifier: .gregorian); here.timeZone = .current
        let noon = try XCTUnwrap(here.date(from: DateComponents(year: 2030, month: 5, day: 6, hour: 12)))
        for zone in ["Pacific/Kiritimati", "Pacific/Pago_Pago", "Europe/Amsterdam"] {
            var there = here; there.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            let day = ChatDateLinks.Selection(date: noon, allDay: true, text: "6 May").date(in: zone)
            XCTAssertEqual(there.dateComponents([.year, .month, .day], from: day), DateComponents(year: 2030, month: 5, day: 6), zone)
            XCTAssertEqual(ChatDateLinks.Selection(date: noon, allDay: false, text: "6 May 12:00").date(in: zone), noon)
        }
    }

    func testTomorrowCountsFromTheDayOfTheMessage() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Amsterdam"))
        func day(_ month: Int, _ day: Int, _ hour: Int = 12, year: Int = 2026) -> Date { calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))! }
        // Thursday 24 December 2026; the message is from Tuesday 8 December.
        let now = day(12, 24), sent = day(12, 8, 9)
        func meant(_ label: String, _ found: Date, sent: Date? = sent) -> Date? { ChatDateLinks.date(found, in: label, sent: sent, now: now, calendar: calendar) }
        XCTAssertEqual(meant("tomorrow at 3pm", day(12, 25, 15)), day(12, 9, 15))
        XCTAssertEqual(meant("tonight", day(12, 24, 18)), day(12, 8, 18))
        XCTAssertEqual(meant("the day before yesterday", day(12, 22)), day(12, 6))
        XCTAssertEqual(meant("Friday at 10:00", day(12, 25, 10)), day(12, 11, 10))
        XCTAssertEqual(meant("Tuesday", day(12, 29)), day(12, 15), "Not the day of the message itself")
        XCTAssertEqual(meant("3:30", day(12, 24, 3)), day(12, 8, 3))
        XCTAssertNil(meant("next Friday", day(1, 1, year: 2027)), "Uncertain, so there is no link")
        XCTAssertNil(meant("last Monday", day(12, 14)))
        XCTAssertEqual(meant("15 January 2030", day(1, 15, year: 2030)), day(1, 15, year: 2030))
        XCTAssertEqual(meant("15 January", day(1, 15, year: 2027), sent: day(12, 20, year: 2024)), day(1, 15, year: 2025))
        XCTAssertEqual(meant("tomorrow", day(12, 25), sent: day(12, 24, 1)), day(12, 25)); XCTAssertEqual(meant("next Friday", day(1, 1), sent: nil), day(1, 1))
    }

    func testAMessageGivesItsOwnDayToItsDateLinks() throws {
        func found(_ sent: Date?) throws -> Date {
            try XCTUnwrap(ChatMessageFormatting.inline("Call me tomorrow at 3pm", calendarLinks: true, sent: sent).runs.compactMap(\.link).first.flatMap(ChatDateLinks.selection)).date
        }
        let calendar = Calendar.current, sent = try XCTUnwrap(calendar.date(byAdding: .day, value: -10, to: Date()))
        XCTAssertEqual(try found(sent), calendar.date(byAdding: .day, value: -10, to: try found(nil)))
    }

    // MARK: Forms and wording

    func testMoreContrastChangesTheFaintColours() throws {
        func colour(_ value: Color, _ name: NSAppearance.Name) throws -> NSColor {
            var result: NSColor?
            try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance { result = NSColor(value).usingColorSpace(.sRGB) }
            return try XCTUnwrap(result)
        }
        // macOS alone makes an appearance with more contrast, so the test sets what the app remembers of it.
        let contrast = NativeIncreasedContrast.shared, usual = contrast.isOn
        defer { contrast.isOn = usual }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            for value in [NativeChatColors.muted, NativeChatColors.separator, NativeChatColors.selected, NativeChatColors.sidebarSelected] {
                contrast.isOn = false; let faint = try colour(value, name)
                contrast.isOn = true; XCTAssertNotEqual(faint, try colour(value, name))
            }
            contrast.isOn = false; let canvas = try colour(NativeChatColors.canvas, name)
            contrast.isOn = true; XCTAssertEqual(canvas, try colour(NativeChatColors.canvas, name))
        }
    }

    func testAddressesCopiedFromTheBrowserNameTheirQuickConnectID() throws {
        for address in ["https://exampleid.us3.quickconnect.to/?launchApp=x#/signin", "https://exampleid.quickconnect.to/webman/index.cgi", "https://192-168-1-5.exampleid.direct.quickconnect.to:5001/"] {
            XCTAssertEqual(try XCTUnwrap(ChatQuickConnectAddress.parse(address), address).id, "exampleid", address)
        }
        XCTAssertThrowsError(try ChatQuickConnectAddress.parse("https://a.b.exampleid.direct.quickconnect.to"))
    }

    func testErrorsNameThePackageThatGaveThem() {
        XCTAssertEqual(ChatAPIError.refusal(402, from: "SYNO.SynologyDrive.Files").message(language: .english), "Synology Drive returned error 402.")
        XCTAssertEqual(ChatAPIError.refusal(402, from: "SYNO.Chat.Post").message(language: .english), "This message no longer exists.")
        guard case .server(119) = ChatAPIError.refusal(119, from: "SYNO.Cal.Cal") else { return XCTFail("Sign-in codes are shared") }
        XCTAssertTrue(ChatAPIError.refusal(402, from: "SYNO.Cal.Event").isDefiniteRefusal)
        XCTAssertFalse(ChatAPIError.refusal(-1, from: "SYNO.Cal.Event").isDefiniteRefusal)
        XCTAssertEqual(ChatAPIError.packageMissing("Synology Calendar").message(language: .english), "Synology Calendar is not installed or not running on this server. Contact your administrator.")
    }

    func testOnlyALockedConversationAsksForThePassword() async throws {
        let model = try await model()
        XCTAssertEqual(model.unreadableReason(23, whenLocked: "Unlock"), "This conversation is not available now.")
        XCTAssertEqual(model.unreadableReason(99, whenLocked: "Unlock"), "This conversation is not available now.")
        server.channels.append(SessionTestServer.channel(26, more: ["encrypted": true]))
        await model.reconnect()
        try await server.wait("listed") { model.channels.contains { $0.id == 26 } }
        XCTAssertEqual(model.unreadableReason(26, whenLocked: "Unlock"), "Unlock")
    }

    // MARK: Sign in

    private struct SignInHost: View {
        let authentication: ChatAuthentication
        @State private var presented: NativeSignInPresentation?
        var body: some View {
            Color.clear.onAppear { presented = NativeSignInPresentation(fixtureAuthentication: authentication) }
                .nativeSignInSheet($presented) { _, _ in }
        }
    }
    private final class RefusingProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let body = request.url?.lastPathComponent == "SYNO.API.Info"
                ? #"{"success":true,"data":{"SYNO.API.Auth":{"path":"auth.cgi","minVersion":1,"maxVersion":7}}}"# : #"{"success":false,"error":{"code":400}}"#
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
        }
    }
    func testARefusedSignInGoesBackToTheFieldItIsAbout() async throws {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [RefusingProtocol.self]
        let window = try await show(SignInHost(authentication: ChatAuthentication(network: URLSession(configuration: configuration))), width: 480, height: 620)
        for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        let sheet = try XCTUnwrap(window.attachedSheet); sheet.alphaValue = 0
        defer { window.endSheet(sheet) }
        func field(_ placeholder: String) throws -> NSTextField { try XCTUnwrap(views(NSTextField.self, in: sheet.contentView).first { $0.placeholderString == placeholder }) }
        func enter(_ text: String, _ placeholder: String) async throws {
            let field = try field(placeholder); XCTAssertTrue(sheet.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.selectAll(nil); editor.insertText(text, replacementRange: editor.selectedRange()); try await settle(sheet, 3)
        }
        let address = "HTTPS address or QuickConnect ID"
        for (server, expected) in [("https://signin.test", "Password"), ("https://bad id.quickconnect.to", address)] {
            try await enter(server, address); try await enter("sam", "Username"); try await enter("fixture-password", "Password")
            XCTAssertTrue(sheet.makeFirstResponder(try field("Username")))
            try press("\r", 36, in: sheet)
            for _ in 0..<100 where (try? field(expected).currentEditor()) == nil { try await settle(sheet, 1) }
            XCTAssertNotNil(try field(expected).currentEditor(), server)
            XCTAssertEqual(try field("Password").stringValue, "fixture-password")
        }
    }
}
