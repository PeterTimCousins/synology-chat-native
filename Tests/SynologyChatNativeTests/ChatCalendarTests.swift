import XCTest
import Combine
@testable import SynologyChatNative

@MainActor final class ChatCalendarTests: XCTestCase {
    override func setUp() { super.setUp(); CalendarProtocol.reset() }
    private func api() async throws -> ChatAPIClient {
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [CalendarProtocol.self]
        let api = try ChatAPIClient(session: .init(baseURL: URL(string: "https://calendar.invalid")!, sid: "synthetic", synoToken: "synthetic"), network: URLSession(configuration: c))
        try await api.discover(); return api
    }
    private func model(journal: ChatCalendarCreationJournal? = nil) async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, makeClient: { session in
            let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [CalendarProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: c))
        }, calendarCreationJournal: journal)
        await model.connect(using: .init(session: .init(baseURL: URL(string: "https://calendar.invalid")!, sid: "synthetic", synoToken: "synthetic"), username: "synthetic", importedFromOfficialApp: false))
        model.liveStatus = .live; model.selection = 93; XCTAssertTrue(model.connected)
        addTeardownBlock { @MainActor in model.signOutLocally() }; return model
    }
    private var post: ChatPost { try! JSONDecoder().decode(ChatPost.self, from: Data(#"{"post_id":123,"channel_id":93,"creator_id":10,"message":"Meet on 15 January 2030 at 10:00","type":"normal","create_at":1000}"#.utf8)) }
    private func draft(_ calendar: ChatCalendar) -> ChatCalendarDraft {
        .init(calendarID: calendar.id, title: "Synthetic event", start: Date(timeIntervalSince1970: 1894701600), end: Date(timeIntervalSince1970: 1894705200), allDay: false, timeZoneID: "Europe/London")
    }
    private func recoveryDirectory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }; return path
    }
    func testTaskListAndCreateUseDocumentedV5RoutesAndVerifyReadback() async throws {
        CalendarProtocol.calendar["cal_type"] = "todo"
        let api = try await api()
        let lists = try await api.calendars(kind: .todo)
        let list = try XCTUnwrap(lists.first)
        XCTAssertEqual(CalendarProtocol.listKind, "\"todo\"")
        XCTAssertTrue(list.eligible(owner: "synthetic", kind: .todo))
        XCTAssertFalse(list.eligible(owner: "synthetic"))
        let draft = ChatCalendarTaskDraft(listID: list.id, title: "Synthetic task 🗂", timeZoneID: "America/New_York",
                                         start: nil, due: Date(timeIntervalSince1970: 1_731_500_000), notes: "Exact notes")
        let task = try await api.createCalendarTask(draft, list: list, owner: "synthetic")
        let fields = try XCTUnwrap(CalendarProtocol.lastTaskCreate)
        XCTAssertEqual(Set(fields.keys).subtracting(["api","method","version"]),
                       ["original_cal_id","summary","tz_id","has_start_time","has_end_time","description","percent_complete","is_all_day","due"])
        XCTAssertEqual(fields["version"], "5")
        XCTAssertEqual(fields["has_start_time"], "false")
        XCTAssertEqual(fields["has_end_time"], "true")
        XCTAssertEqual(fields["due"], "1731500000")
        XCTAssertEqual(CalendarProtocol.taskReadID, "541")
        XCTAssertEqual(task.evt_id, 541)
        XCTAssertEqual(CalendarProtocol.taskWrites, 1)
    }
    func testCalendarTaskVerificationRejectsChangedOwnerAndDates() async throws {
        CalendarProtocol.calendar["cal_type"] = "todo"
        let api = try await api()
        let lists = try await api.calendars(kind: .todo)
        let list = try XCTUnwrap(lists.first)
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-17T04:30:00Z"))
        let draft = ChatCalendarTaskDraft(listID: list.id, title: "All-day task", timeZoneID: "America/New_York",
                                         start: date, due: date, allDay: true)
        let task = try await api.createCalendarTask(draft, list: list, owner: "synthetic")
        let civilDay = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-16T00:00:00Z"))
        XCTAssertEqual(task.dtstart, Int64(civilDay.timeIntervalSince1970))
        XCTAssertEqual(task.due, task.dtstart)
        for patch: [String: Any] in [["owner_name":"another-owner"], ["due":1], ["has_start_time":false], ["percent_complete":100]] {
            CalendarProtocol.taskPatch = patch
            do {
                _ = try await api.createCalendarTask(draft, list: list, owner: "synthetic")
                XCTFail("Changed task was accepted as the canonical result")
            } catch ChatAPIError.invalidResponse { }
        }
        XCTAssertEqual(CalendarProtocol.taskWrites, 5, "A failed readback must never automatically repeat create")
    }
    func testTaskRecoverySurvivesRestartAndGuardsBothKindsOfCreation() async throws {
        CalendarProtocol.calendar["cal_type"] = "todo"
        let directory = try recoveryDirectory()
        let first = try await model(journal: .init(directory: directory))
        let options = try await first.loadCalendarTaskOptions(for: post)
        let list = try XCTUnwrap(options.calendars.first)
        let draft = ChatCalendarTaskDraft(listID: list.id, title: "Review plans", timeZoneID: options.timeZoneID,
                                          due: Date(timeIntervalSince1970: 1_894_701_600))
        CalendarProtocol.taskPatch = ["due": 1]
        do {
            _ = try await first.createCalendarTask(draft, post: post, snapshot: options)
            XCTFail("Changed due date was accepted")
        } catch is ChatCalendarFailure { }
        let receipt = try XCTUnwrap(first.pendingCalendarCreation(for: post))
        first.signOutLocally()

        let restarted = try await model(journal: .init(directory: directory))
        XCTAssertEqual(restarted.pendingCalendarCreation(for: post), receipt)
        do { _ = try await restarted.loadCalendarTaskOptions(for: post); XCTFail() } catch ChatAPIError.connection { }
        do { _ = try await restarted.loadCalendarEventOptions(for: post); XCTFail() } catch ChatAPIError.connection { }
        try restarted.acknowledgeCalendarCreation(for: post, reviewed: receipt, expectedGeneration: restarted.accountGeneration)
        XCTAssertEqual(CalendarProtocol.taskWrites, 1)
        XCTAssertEqual(CalendarProtocol.writes, 0)

        CalendarProtocol.taskPatch = [:]
        let refreshed = try await restarted.loadCalendarTaskOptions(for: post)
        let task = try await restarted.createCalendarTask(draft, post: post, snapshot: refreshed)
        XCTAssertEqual(task.summary, draft.title)
        XCTAssertEqual(CalendarProtocol.taskWrites, 2)
        XCTAssertNil(restarted.pendingCalendarCreation(for: post))
        restarted.refreshCalendarCreationRecovery()
        XCTAssertTrue(restarted.canCreateCalendarEvent(post))
    }
    func testTaskListPermissionChangeBetweenReviewAndCreateStopsBeforeWrite() async throws {
        CalendarProtocol.calendar["cal_type"] = "todo"
        let model = try await model(journal: .init(directory: recoveryDirectory()))
        let options = try await model.loadCalendarTaskOptions(for: post)
        let draft = ChatCalendarTaskDraft(listID: try XCTUnwrap(options.calendars.first).id,
                                          title: "Private task", timeZoneID: options.timeZoneID)
        CalendarProtocol.acl["DSM_GROUP"] = ["shared"]
        do {
            _ = try await model.createCalendarTask(draft, post: post, snapshot: options)
            XCTFail("An unreviewed sharing change was accepted")
        } catch is ChatCalendarFailure { }
        XCTAssertEqual(CalendarProtocol.taskWrites, 0)
        XCTAssertNil(model.pendingCalendarCreation(for: post))
    }
    func testUnconfirmedCreateSurvivesNewModelAndExplicitReviewNeverReplays() async throws {
        let dir = try recoveryDirectory()
        let first = try await model(journal: .init(directory: dir))
        let options = try await first.loadCalendarEventOptions(for: post)
        CalendarProtocol.mismatch = true
        do { _ = try await first.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options); XCTFail() } catch {}
        first.signOutLocally()
        let restarted = try await model(journal: .init(directory: dir))
        XCTAssertTrue(restarted.uncertainCalendarPosts.contains(post.id))
        XCTAssertTrue(restarted.canReviewCalendarEvent(post)); XCTAssertFalse(restarted.canCreateCalendarEvent(post))
        do { _ = try await restarted.loadCalendarEventOptions(for: post); XCTFail() } catch {}
        XCTAssertEqual(CalendarProtocol.writes, 1)
        try restarted.acknowledgeCalendarCreation(for: post, reviewed: try XCTUnwrap(restarted.pendingCalendarCreation(for: post)), expectedGeneration: restarted.accountGeneration)
        XCTAssertTrue(restarted.uncertainCalendarPosts.isEmpty); XCTAssertTrue(restarted.canCreateCalendarEvent(post))
        XCTAssertEqual(CalendarProtocol.writes, 1)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        let data = try Data(contentsOf: XCTUnwrap(files.first))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Synthetic event"))
        XCTAssertTrue(try ChatCalendarCreationJournal(directory: dir).activate(scope: String(repeating: "a", count: 64)).isEmpty)
    }
    func testAcknowledgementIsBoundToExactReviewedRequestAndReceiptContainsOnlyMetadata() async throws {
        let dir = try recoveryDirectory(), first = try await model(journal: .init(directory: dir))
        CalendarProtocol.mismatch = true
        let options = try await first.loadCalendarEventOptions(for: post)
        do { _ = try await first.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options); XCTFail() } catch {}
        let original = try XCTUnwrap(first.pendingCalendarCreation(for: post))
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first { $0.pathExtension == "json" })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let records = try XCTUnwrap(json["records"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(records.first).keys), ["id", "channelID", "operationID", "createdAt"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        try first.acknowledgeCalendarCreation(for: post, reviewed: original, expectedGeneration: first.accountGeneration)
        let secondOptions = try await first.loadCalendarEventOptions(for: post)
        do { _ = try await first.createCalendarEvent(draft(secondOptions.calendars[0]), post: post, snapshot: secondOptions); XCTFail() } catch {}
        do { try first.acknowledgeCalendarCreation(for: post, reviewed: original, expectedGeneration: first.accountGeneration); XCTFail("Cleared a different request") } catch {}
        XCTAssertNotEqual(first.pendingCalendarCreation(for: post)?.operationID, original.operationID)
        XCTAssertTrue(first.uncertainCalendarPosts.contains(post.id)); XCTAssertEqual(CalendarProtocol.writes, 2)
    }
    func testConfirmedCreateClearsDurableReceiptAndStaleReviewCannotClearAnotherRequest() async throws {
        let dir = try recoveryDirectory(), first = try await model(journal: .init(directory: dir))
        let options = try await first.loadCalendarEventOptions(for: post)
        _ = try await first.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options)
        let restarted = try await model(journal: .init(directory: dir))
        XCTAssertTrue(restarted.uncertainCalendarPosts.isEmpty); XCTAssertNil(restarted.calendarRecoveryError)
        CalendarProtocol.mismatch = true
        let fresh = try await restarted.loadCalendarEventOptions(for: post)
        do { _ = try await restarted.createCalendarEvent(draft(fresh.calendars[0]), post: post, snapshot: fresh); XCTFail() } catch {}
        do { try restarted.acknowledgeCalendarCreation(for: post, reviewed: try XCTUnwrap(restarted.pendingCalendarCreation(for: post)), expectedGeneration: restarted.accountGeneration - 1); XCTFail() } catch {}
        XCTAssertTrue(restarted.uncertainCalendarPosts.contains(post.id)); XCTAssertEqual(CalendarProtocol.writes, 2)
    }
    func testUnreadableRecoveryStorageDisablesCreationBeforeNetworkWrite() async throws {
        let dir = try recoveryDirectory(), first = try await model(journal: .init(directory: dir))
        let options = try await first.loadCalendarEventOptions(for: post)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let scope = try XCTUnwrap(files.first(where: { $0.pathExtension == "lock" })).deletingPathExtension().lastPathComponent
        try Data("invalid saved state".utf8).write(to: dir.appendingPathComponent(scope + ".json"))
        do { _ = try await first.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options); XCTFail() } catch {}
        XCTAssertEqual(CalendarProtocol.writes, 0); XCTAssertNotNil(first.calendarRecoveryError)
        XCTAssertFalse(first.canCreateCalendarEvent(post)); XCTAssertTrue(first.canReviewCalendarEvent(post))
    }
    func testAnotherModelCannotAcknowledgeAnInFlightCalendarRequest() async throws {
        let dir = try recoveryDirectory(), first = try await model(journal: .init(directory: dir))
        let options = try await first.loadCalendarEventOptions(for: post)
        let started = expectation(description: "dispatched")
        CalendarProtocol.hold = true; CalendarProtocol.onWrite = { started.fulfill() }
        let task = Task { try await first.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options) }
        await fulfillment(of: [started], timeout: 2)
        let second = try await model(journal: .init(directory: dir))
        XCTAssertTrue(second.uncertainCalendarPosts.contains(post.id))
        do { try second.acknowledgeCalendarCreation(for: post, reviewed: try XCTUnwrap(second.pendingCalendarCreation(for: post)), expectedGeneration: second.accountGeneration); XCTFail() } catch {}
        CalendarProtocol.held?.finish(["success": true, "data": CalendarProtocol.event]); CalendarProtocol.held = nil
        _ = try await task.value
        second.refreshCalendarCreationRecovery()
        XCTAssertTrue(second.uncertainCalendarPosts.isEmpty); XCTAssertEqual(CalendarProtocol.writes, 1)
    }
    func testMultipleRemindersRoundTripThroughModelAndFreshCanonicalRead() async throws {
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        var d = draft(options.calendars[0])
        var relative = ChatCalendarReminder();relative.amount = 2;relative.unit = .hours;relative.reference = .end
        var absolute = ChatCalendarReminder();absolute.kind = .absolute;absolute.date = d.start.addingTimeInterval(-86400)
        d.reminders = [relative,absolute]
        let event = try await model.createCalendarEvent(d,post:post,snapshot:options)
        XCTAssertTrue(try event.matches(d,calendar:options.calendars[0]))
        XCTAssertEqual(event.notify_setting.count,2)
        XCTAssertEqual(event.notify_setting[0]["duration"]?["minutes"],.integer(-120))
        XCTAssertEqual(event.notify_setting[1]["datetime"]?["utc_seconds"],.integer(1894615200))
        XCTAssertEqual(CalendarProtocol.writes,1);XCTAssertEqual(CalendarProtocol.eventReads,1)
        XCTAssertEqual(CalendarProtocol.lastCreate?["participant"],"[]")
        XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testChangedOrMissingReminderReadbackRetainsNoReplayGuard() async throws {
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        var d = draft(options.calendars[0]);d.reminders = [.init()]
        CalendarProtocol.eventPatch = ["notify_setting":[]]
        do { _ = try await model.createCalendarEvent(d,post:post,snapshot:options);XCTFail("Missing reminder confirmed") } catch {}
        XCTAssertTrue(model.uncertainCalendarPosts.contains(post.id))
        do { _ = try await model.createCalendarEvent(d,post:post,snapshot:options);XCTFail("Uncertain create replayed") } catch {}
        XCTAssertEqual(CalendarProtocol.writes,1)
    }
    func testInvalidReminderStopsBeforeDispatchAndDoesNotCreateRecoveryRecord() async throws {
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        var d = draft(options.calendars[0]),invalid = ChatCalendarReminder();invalid.amount = -1;d.reminders = [invalid]
        do { _ = try await model.createCalendarEvent(d,post:post,snapshot:options);XCTFail("Invalid amount dispatched") } catch {}
        XCTAssertEqual(CalendarProtocol.writes,0);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testRecurringEventNotesAndLocationRoundTripThroughActualModel() async throws {
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        var d = draft(options.calendars[0]);d.notes = "Synthetic notes — café 🟣\nSecond line";d.location = "Synthetic room"
        d.recurrence.frequency = .week;d.recurrence.interval = 2;d.recurrence.weekdays = [.monday,.thursday];d.recurrence.ending = .count;d.recurrence.count = 6
        let event = try await model.createCalendarEvent(d,post:post,snapshot:options)
        XCTAssertEqual(event.description,d.notes);XCTAssertEqual(event.location_info?["name"],.string(d.location))
        XCTAssertTrue(event.is_repeat_evt);XCTAssertTrue(try event.matches(d,calendar:options.calendars[0]))
        XCTAssertEqual(CalendarProtocol.writes,1);XCTAssertEqual(CalendarProtocol.eventReads,1)
        XCTAssertEqual(CalendarProtocol.lastCreate?["participant"],"[]");XCTAssertEqual(CalendarProtocol.lastCreate?["notify_setting"],"[]")
        XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testChangedRecurrenceReadbackRetainsDurableUncertaintyWithoutRetry() async throws {
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        var d = draft(options.calendars[0]);d.recurrence.frequency = .day
        CalendarProtocol.eventPatch = ["repeat_setting":["type":"day","interval":2,"end":["type":"never"]]]
        do { _ = try await model.createCalendarEvent(d,post:post,snapshot:options);XCTFail("Changed cadence confirmed") } catch {}
        XCTAssertTrue(model.uncertainCalendarPosts.contains(post.id))
        do { _ = try await model.createCalendarEvent(d,post:post,snapshot:options);XCTFail("Repeated uncertain event") } catch {}
        XCTAssertEqual(CalendarProtocol.writes,1)
    }
    func testNotesAndPlainLocationCanonicalChecksRejectLostOrAlteredDetails() throws {
        let calendar = try JSONDecoder().decode(ChatCalendar.self,from:JSONSerialization.data(withJSONObject:CalendarProtocol.calendar))
        var d = draft(calendar);d.notes = "Exact notes";d.location = "Exact room"
        let parameters = try d.parameters(calendar:calendar)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(parameters)) as? [String:Any])
        fields["evt_id"] = 1234;fields["participant"] = [];fields["notify_setting"] = []
        func event(_ value:[String:Any]) throws -> ChatCalendarEvent { try JSONDecoder().decode(ChatCalendarEvent.self,from:JSONSerialization.data(withJSONObject:value)) }
        XCTAssertTrue(try event(fields).matches(d,calendar:calendar))
        for patch:[String:Any] in [["description":"Other notes"],["description":NSNull()],["location_info":NSNull()],["location_info":["name":"Other room"]],["location_info":["name":"Exact room","map_type":"google"]],["location_info":["name":"Exact room","gps":["lat":52,"lng":0]]]] {
            var changed = fields;changed.merge(patch) { _,new in new };XCTAssertFalse(try event(changed).matches(d,calendar:calendar))
        }
    }
    func testMessageRowRechecksPreferenceAfterSettingsInvalidatesBackgroundRead() async throws {
        let model = try await model()
        await model.ensureCalendarDetection()
        _ = try await model.loadCalendarDetectionPreference()
        CalendarProtocol.enabled = false
        await model.ensureCalendarDetection()
        XCTAssertEqual(model.calendarDetection, false)
        XCTAssertEqual(CalendarProtocol.preferenceWrites, 0)
    }
    func testLateMessageRowReadPreservesForegroundCalendarPreference() async throws {
        let model = try await model()
        let started = expectation(description: "Message row requested the preference")
        CalendarProtocol.onNextPreferenceRead = { request in
            CalendarProtocol.held = request
            started.fulfill()
        }
        let row = Task { await model.ensureCalendarDetection() }
        await fulfillment(of: [started], timeout: 2)
        let delayed = try XCTUnwrap(CalendarProtocol.held)
        CalendarProtocol.enabled = false
        do {
            _ = try await model.loadCalendarEventOptions(for: post)
            XCTFail("Date detection was disabled on the server")
        } catch is ChatCalendarFailure {}
        delayed.finish(["success": true, "data": ["preferences": ["calendar_enable": true]]])
        await row.value
        XCTAssertEqual(model.calendarDetection, false)
        XCTAssertEqual(CalendarProtocol.preferenceWrites, 0)
    }
    func testMountingMessageRowsPublishesDateDetectionOnceAndPreservesNewerPreference() async throws {
        let model = try await model()
        var values: [Bool?] = []
        let subscription = model.$calendarDetection.dropFirst().sink { values.append($0) }
        defer { subscription.cancel() }

        let rows = (0..<12).map { _ in Task { await model.ensureCalendarDetection() } }
        for row in rows { await row.value }
        XCTAssertEqual(values, [true])

        CalendarProtocol.enabled = false
        do {
            _ = try await model.loadCalendarEventOptions(for: post)
            XCTFail("Date detection was disabled on the server")
        } catch is ChatCalendarFailure {}
        await model.ensureCalendarDetection()
        XCTAssertEqual(model.calendarDetection, false)
        XCTAssertEqual(values, [true, false])
        XCTAssertEqual(CalendarProtocol.preferenceWrites, 0)
    }
    func testCalendarPreferenceUsesSingleFieldPatchAndVerifiedReadback() async throws {
        let model = try await model(),before = try await model.loadCalendarDetectionPreference()
        XCTAssertTrue(before.enabled)
        let after = try await model.saveCalendarDetectionPreference(false,original:before)
        XCTAssertFalse(after.enabled);XCTAssertEqual(model.calendarDetection,false)
        XCTAssertEqual(CalendarProtocol.preferenceWrites,1)
        XCTAssertEqual(Set(CalendarProtocol.lastPreferencePatch?.keys.map { $0 } ?? []),["api","method","version","calendar_enable"])
        XCTAssertEqual(CalendarProtocol.lastPreferencePatch?["calendar_enable"],"false")
        XCTAssertFalse(model.calendarSettingsNeedRefresh);XCTAssertFalse(model.calendarSettingsBusy)
    }
    func testCalendarPreferenceRejectsChangedServerAndStaleAccountWithoutWriting() async throws {
        let model = try await model(),before = try await model.loadCalendarDetectionPreference()
        CalendarProtocol.enabled = false
        do { _ = try await model.saveCalendarDetectionPreference(false,original:before);XCTFail("Overwrote external change") } catch {}
        XCTAssertEqual(CalendarProtocol.preferenceWrites,0)
        model.signOutLocally()
        do { _ = try await model.saveCalendarDetectionPreference(false,original:before);XCTFail("Accepted old account") } catch {}
        XCTAssertEqual(CalendarProtocol.preferenceWrites,0)
    }
    func testUnconfirmedCalendarPreferenceRequiresReadBeforeAnotherWrite() async throws {
        let model = try await model(),before = try await model.loadCalendarDetectionPreference()
        CalendarProtocol.refusePreference = true
        do { _ = try await model.saveCalendarDetectionPreference(false,original:before);XCTFail("Accepted unconfirmed write") } catch {}
        XCTAssertTrue(model.calendarSettingsNeedRefresh);XCTAssertEqual(CalendarProtocol.preferenceWrites,1)
        do { _ = try await model.saveCalendarDetectionPreference(false,original:before);XCTFail("Repeated uncertain write") } catch {}
        XCTAssertEqual(CalendarProtocol.preferenceWrites,1)
        _ = try await model.loadCalendarDetectionPreference();XCTAssertFalse(model.calendarSettingsNeedRefresh)
    }
    func testCancelledCalendarPreferenceSaveDoesNotPublishReadbackAndBlocksRetry() async throws {
        let model = try await model(),before = try await model.loadCalendarDetectionPreference(),started = expectation(description:"Preference dispatched")
        CalendarProtocol.holdPreference = true;CalendarProtocol.onWrite = { started.fulfill() }
        let action = Task { try await model.saveCalendarDetectionPreference(false,original:before) }
        await fulfillment(of:[started],timeout:2);action.cancel()
        CalendarProtocol.held?.finish(["success":true,"data":[:]]);CalendarProtocol.held = nil
        do { _ = try await action.value;XCTFail("Cancelled save published") } catch {}
        XCTAssertTrue(model.calendarSettingsNeedRefresh);XCTAssertFalse(model.calendarSettingsBusy)
        XCTAssertEqual(model.calendarDetection,true);XCTAssertEqual(CalendarProtocol.preferenceWrites,1)
    }
    func testCalendarDetectionPreservesCodeURLsAndUnicodeAndRoundTripsStrictDestinations() throws {
        let text = ChatMessageFormatting.inline("👋 Meet on 15 January 2030 at 10:00. `15 January 2030` https://example.test/2030-01-15", calendarLinks: true)
        let dates = text.runs.compactMap(\.link).filter { $0.scheme == "synology-chat-calendar" }
        XCTAssertEqual(dates.count, 1)
        let date = try XCTUnwrap(dates.first.flatMap(ChatDateLinks.selection)); XCTAssertFalse(date.allDay)
        XCTAssertEqual(date.destination, dates.first)
        XCTAssertTrue(text.runs.contains { $0.link?.scheme == "https" })
        XCTAssertTrue(text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true && $0.link == nil })
        XCTAssertTrue(ChatMessageFormatting.inline("15 January 2030").runs.allSatisfy { $0.link == nil })
        let allDay = ChatMessageFormatting.inline("15 January 2030", calendarLinks: true)
        XCTAssertTrue(try XCTUnwrap(allDay.runs.compactMap(\.link).first.flatMap(ChatDateLinks.selection)).allDay)
        for raw in ["synology-chat-calendar://event?date=-1&allDay=1&text=date", "synology-chat-calendar://event?date=1&allDay=1&text=date&extra=1", "https://event?date=1&allDay=1&text=date", "synology-chat-calendar://event?date=1&allDay=1&text=date#fragment"] {
            XCTAssertNil(ChatDateLinks.selection(URL(string: raw)!))
        }
    }
    func testDetectedEnglishTimesRetainTheirTimeInTheCalendarPopup() throws {
        for phrase in ["15 January 2030, 10 a.m.", "15 January 2030, 10 p.m.", "tomorrow morning", "next Friday evening"] {
            let rendered = ChatMessageFormatting.inline(phrase, calendarLinks: true)
            let selection = try XCTUnwrap(rendered.runs.compactMap(\.link).first.flatMap(ChatDateLinks.selection), phrase)
            XCTAssertFalse(selection.allDay, phrase)
        }
    }
    func testAllDayUsesCivilUTCAndExclusiveEndAcrossDSTAndTimedUsesInstants() throws {
        let cal = try JSONDecoder().decode(ChatCalendar.self, from: JSONSerialization.data(withJSONObject: CalendarProtocol.calendar))
        var d = draft(cal)
        let iso = ISO8601DateFormatter()
        d.start = iso.date(from: "2026-03-28T18:00:00Z")!; d.end = iso.date(from: "2026-03-29T18:00:00Z")!; d.allDay = true
        let p = try d.parameters(calendar: cal)
        XCTAssertEqual(try encoded(p["dtstart"]), "1774656000") // March 28 UTC civil midnight
        XCTAssertEqual(try encoded(p["dtend"]), "1774828800") // March 30 exclusive
        XCTAssertEqual(try encoded(p["tz_id"]), #""""#)
        d.allDay = false
        let timed = try d.parameters(calendar: cal)
        XCTAssertEqual(try encoded(timed["dtstart"]), String(Int64(d.start.timeIntervalSince1970)))
        for invalid in ["", "Invalid/Zone"] { d.timeZoneID = invalid; XCTAssertThrowsError(try d.parameters(calendar: cal)) }
        d.timeZoneID = "Europe/London"; d.end = d.start; XCTAssertThrowsError(try d.parameters(calendar: cal))
        d.end = d.start.addingTimeInterval(3600); d.title = "  \n"; XCTAssertThrowsError(try d.parameters(calendar: cal))
    }
    private func encoded(_ p: ChatParameter?) throws -> String { String(decoding: try JSONEncoder().encode(XCTUnwrap(p)), as: UTF8.self) }
    func testAccountChangeAtCalendarReceiptPublicationCannotDispatchInvitations() async throws {
        let directory = try recoveryDirectory(),model = try await model(journal:.init(directory:directory)),options = try await model.loadCalendarEventOptions(for:post)
        var value = draft(options.calendars[0]);value.attendees = [try .email("synthetic@example.invalid")]
        let observer = model.$uncertainCalendarPosts.sink { ids in if ids.contains(123) { model.signOutLocally() } }
        defer { observer.cancel() }
        do { _ = try await model.createCalendarEvent(value,post:post,snapshot:options,invitationReview:value);XCTFail() } catch is CancellationError { }
        XCTAssertEqual(CalendarProtocol.writes,0)
        XCTAssertTrue(model.uncertainCalendarPosts.isEmpty,"Sign-out cannot retain an old account's published receipt")
        let reopened = try await self.model(journal:.init(directory:directory))
        XCTAssertTrue(reopened.uncertainCalendarPosts.isEmpty)
    }
    private func peer(_ patch:[String:Any] = [:])->[String:Any] {
        var result:[String:Any] = ["user_id":20,"username":"synthetic-peer","nickname":"Synthetic colleague","type":"human","human_type":"dsm","user_props":["email":"synthetic-peer@example.invalid"]]
        result.merge(patch) { _,new in new };return result
    }
    func testInvitationCreateRequiresExactDraftReviewAndDocumentedParticipantWire() async throws {
        CalendarProtocol.extraUsers = [peer()]
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        XCTAssertEqual(options.invitees.map(\.attendee.userID),[20])
        var value = draft(options.calendars[0]);value.attendees = [try .dsm(userID:20,username:"synthetic-peer"),try .email("external@example.invalid")]
        var wrong = value;wrong.title = "Older reviewed title"
        for review:ChatCalendarDraft? in [nil,wrong] {
            do { _ = try await model.createCalendarEvent(value,post:post,snapshot:options,invitationReview:review);XCTFail() } catch { }
        }
        XCTAssertEqual(CalendarProtocol.writes,0);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
        let event = try await model.createCalendarEvent(value,post:post,snapshot:options,invitationReview:value)
        XCTAssertEqual(event.participant.count,2);XCTAssertEqual(CalendarProtocol.writes,1);XCTAssertEqual(CalendarProtocol.eventReads,1)
        let wire = try XCTUnwrap(CalendarProtocol.lastCreate?["participant"])
        let recipients = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(wire.utf8)) as? [[String:String]])
        XCTAssertEqual(recipients.map { $0["user_name"] },["synthetic-peer","external@example.invalid"])
        XCTAssertTrue(recipients.allSatisfy { Set($0.keys) == ["type","user_name","status","role"] && $0["role"] == "attendee" && $0["status"] == "needs_action" })
        XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testFreshInviteeChangesAndAccountEmailAliasesStopBeforeDispatch() async throws {
        CalendarProtocol.extraUsers = [peer()]
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        var value = draft(options.calendars[0]);value.attendees = [try .dsm(userID:20,username:"synthetic-peer")]
        for patch:[String:Any] in [["is_disabled":true],["delete_at":1],["username":"Renamed"],["human_type":"guest"],["user_id":21]] {
            CalendarProtocol.extraUsers = [peer(patch)]
            do { _ = try await model.createCalendarEvent(value,post:post,snapshot:options,invitationReview:value);XCTFail() } catch { }
            XCTAssertEqual(CalendarProtocol.writes,0);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
        }
        CalendarProtocol.extraUsers = [peer()];value.attendees.append(try .email("synthetic-peer@example.invalid"))
        do { _ = try await model.createCalendarEvent(value,post:post,snapshot:options,invitationReview:value);XCTFail() } catch { }
        XCTAssertEqual(CalendarProtocol.writes,0)
    }
    func testUnexpectedCanonicalInviteeRetainsDurableProtectionWithoutRepeatingInvitations() async throws {
        let directory = try recoveryDirectory(),first = try await model(journal:.init(directory:directory)),options = try await first.loadCalendarEventOptions(for:post)
        var value = draft(options.calendars[0]);value.attendees = [try .email("synthetic@example.invalid")]
        CalendarProtocol.eventPatch = ["participant":[["type":"email","user_name":"unexpected@example.invalid","role":"attendee","status":"needs_action"]]]
        do { _ = try await first.createCalendarEvent(value,post:post,snapshot:options,invitationReview:value);XCTFail() } catch { }
        XCTAssertEqual(CalendarProtocol.writes,1);XCTAssertTrue(first.uncertainCalendarPosts.contains(post.id))
        first.signOutLocally();let second = try await model(journal:.init(directory:directory))
        XCTAssertTrue(second.uncertainCalendarPosts.contains(post.id))
        do { _ = try await second.loadCalendarEventOptions(for:post);XCTFail() } catch { }
        XCTAssertEqual(CalendarProtocol.writes,1)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil).first { $0.pathExtension == "json" })
        let stored = try String(contentsOf:file,encoding:.utf8)
        XCTAssertFalse(stored.contains("synthetic@example.invalid"));XCTAssertFalse(stored.contains(value.title))
    }
    func testKnownRSVPChangeAndOwnOrganizerAreAcceptedWithoutAssumingInvitationDelivery() async throws {
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post)
        var value = draft(options.calendars[0]);value.attendees = [try .email("synthetic@example.invalid")]
        CalendarProtocol.eventPatch = ["participant":[["type":"dsm","user_name":"synthetic","role":"organizer","status":"accepted"],["type":"email","user_name":"synthetic@example.invalid","role":"attendee","status":"accepted"]]]
        let event = try await model.createCalendarEvent(value,post:post,snapshot:options,invitationReview:value)
        XCTAssertEqual(event.participant.count,2);XCTAssertEqual(CalendarProtocol.writes,1);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testRefreshReadsCurrentInviteeIdentityWithoutMutatingTheCachedDirectory() async throws {
        CalendarProtocol.extraUsers = [peer()]
        let model = try await model(),first = try await model.loadCalendarEventOptions(for:post)
        XCTAssertEqual(first.invitees.first?.attendee.address,"synthetic-peer")
        CalendarProtocol.extraUsers = [peer(["username":"renamed-peer","nickname":"Updated synthetic name"])]
        let refreshed = try await model.loadCalendarEventOptions(for:post)
        XCTAssertEqual(refreshed.invitees.first?.attendee.address,"renamed-peer")
        XCTAssertEqual(refreshed.invitees.first?.name,"Updated synthetic name")
        XCTAssertEqual(model.directory.first(where:{ $0.user_id == 20 })?.username,"synthetic-peer")
        XCTAssertEqual(CalendarProtocol.writes,0)
    }
    private func sharedCalendar(_ id:String = "shared-alias")->[String:Any] {
        ["cal_id":id,"original_cal_id":"/other/original/","cal_displayname":"Shared team planning","original_ug_name":"other","cal_privilege":"RW","cal_type":"event","cal_public_sharing_id":"","is_hidden_in_list":false]
    }
    func testSharedCalendarRequiresOptInAndExactVisibilityReviewBeforeCanonicalCreate() async throws {
        CalendarProtocol.extraCalendars = [sharedCalendar()]
        let model = try await model(),ordinary = try await model.loadCalendarEventOptions(for:post)
        XCTAssertEqual(ordinary.calendars.map(\.id),["own"]);XCTAssertTrue(ordinary.reviewRequiredCalendarIDs.isEmpty)
        let expanded = try await model.loadCalendarEventOptions(for:post,includeShared:true)
        XCTAssertEqual(expanded.calendars.map(\.id),["own","shared-alias"]);XCTAssertEqual(expanded.reviewRequiredCalendarIDs,["shared-alias"])
        let calendar = try XCTUnwrap(expanded.calendars.first { $0.id == "shared-alias" }),value = draft(calendar)
        for acknowledgement:String? in [nil,"own","different-alias"] {
            do { _ = try await model.createCalendarEvent(value,post:post,snapshot:expanded,sharedCalendarReview:acknowledgement);XCTFail() } catch { }
        }
        XCTAssertEqual(CalendarProtocol.writes,0);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
        let event = try await model.createCalendarEvent(value,post:post,snapshot:expanded,sharedCalendarReview:calendar.id)
        XCTAssertEqual(event.original_cal_id,"/other/original/");XCTAssertEqual(CalendarProtocol.writes,1)
        XCTAssertEqual(CalendarProtocol.lastCreate?["cal_id"],#""shared-alias""#)
        XCTAssertEqual(try JSONDecoder().decode(String.self,from:Data(XCTUnwrap(CalendarProtocol.lastCreate?["original_cal_id"]).utf8)),"/other/original/")
        XCTAssertEqual(CalendarProtocol.lastCreate?["participant"],"[]");XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testExpandedListPreservesServerPrivateCalendarOrderAndInitialDefault() async throws {
        var second = CalendarProtocol.calendar;second["cal_id"] = "a-secondary";second["original_cal_id"] = "a-secondary-original";second["cal_displayname"] = "Another private calendar"
        CalendarProtocol.extraCalendars = [sharedCalendar(),second]
        let model = try await model()
        let ordinary = try await model.loadCalendarEventOptions(for:post)
        XCTAssertEqual(ordinary.calendars.map(\.id),["own","a-secondary"])
        let expanded = try await model.loadCalendarEventOptions(for:post,includeShared:true)
        XCTAssertEqual(expanded.calendars.map(\.id),["own","a-secondary","shared-alias"])
        XCTAssertEqual(expanded.calendars.first?.id,ordinary.calendars.first?.id)
        XCTAssertEqual(CalendarProtocol.writes,0)
    }
    func testOwnedSharedPublishedAndUnknownPrivacyCalendarsNeverGetPrivateClassification() async throws {
        let model = try await model()
        for acl:[String:Any] in [["DSM_USER":[["name":"synthetic-peer"]],"DSM_GROUP":[]],["DSM_USER":[]]] {
            CalendarProtocol.acl = acl
            do { _ = try await model.loadCalendarEventOptions(for:post);XCTFail() } catch { }
            let expanded = try await model.loadCalendarEventOptions(for:post,includeShared:true)
            XCTAssertEqual(expanded.reviewRequiredCalendarIDs,["own"])
            do { _ = try await model.createCalendarEvent(draft(expanded.calendars[0]),post:post,snapshot:expanded);XCTFail() } catch { }
        }
        CalendarProtocol.acl = ["DSM_USER":[],"DSM_GROUP":[]];CalendarProtocol.calendar["cal_public_sharing_id"] = "public-token"
        let published = try await model.loadCalendarEventOptions(for:post,includeShared:true)
        XCTAssertEqual(published.reviewRequiredCalendarIDs,["own"]);XCTAssertEqual(CalendarProtocol.writes,0)
    }
    func testExpandedCalendarsExcludeReadOnlyHiddenTodoInvalidAndDuplicateDestinations() async throws {
        let model = try await model()
        for (key,value):(String,Any) in [("cal_privilege","RO"),("is_hidden_in_list",true),("cal_type","todo"),("original_cal_id",""),("original_ug_name","")] {
            var calendar = sharedCalendar();calendar[key] = value;CalendarProtocol.extraCalendars = [calendar]
            let options = try await model.loadCalendarEventOptions(for:post,includeShared:true)
            XCTAssertEqual(options.calendars.map(\.id),["own"]);XCTAssertTrue(options.reviewRequiredCalendarIDs.isEmpty)
        }
        CalendarProtocol.extraCalendars = [CalendarProtocol.calendar]
        do { _ = try await model.loadCalendarEventOptions(for:post,includeShared:true);XCTFail() } catch ChatAPIError.invalidResponse { }
        XCTAssertEqual(CalendarProtocol.writes,0)
    }
    func testSharedCalendarFreshPermissionDestinationAndOwnerChangesStopBeforeDispatch() async throws {
        CalendarProtocol.extraCalendars = [sharedCalendar()]
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post,includeShared:true)
        let calendar = try XCTUnwrap(options.calendars.first { $0.id == "shared-alias" }),value = draft(calendar)
        for patch:[String:Any] in [["cal_id":"redirect"],["original_cal_id":"wrong-original"],["original_ug_name":"wrong-owner"],["cal_privilege":"RO"],["cal_displayname":"Renamed destination"],["cal_public_sharing_id":"now-published"],["is_hidden_in_list":true]] {
            var changed = sharedCalendar();changed.merge(patch) { _,new in new };CalendarProtocol.freshCalendars[calendar.id] = changed
            do { _ = try await model.createCalendarEvent(value,post:post,snapshot:options,sharedCalendarReview:calendar.id);XCTFail("Changed destination dispatched") } catch { }
            XCTAssertEqual(CalendarProtocol.writes,0);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
        }
    }
    func testSharedCalendarUncertainOutcomeRetainsSameDurableNoReplayProtection() async throws {
        CalendarProtocol.extraCalendars = [sharedCalendar()]
        let directory = try recoveryDirectory(),first = try await model(journal:.init(directory:directory))
        let options = try await first.loadCalendarEventOptions(for:post,includeShared:true),calendar = try XCTUnwrap(options.calendars.first { $0.id == "shared-alias" })
        CalendarProtocol.mismatch = true
        do { _ = try await first.createCalendarEvent(draft(calendar),post:post,snapshot:options,sharedCalendarReview:calendar.id);XCTFail() } catch { }
        XCTAssertEqual(CalendarProtocol.writes,1);first.signOutLocally()
        let second = try await model(journal:.init(directory:directory))
        XCTAssertTrue(second.uncertainCalendarPosts.contains(post.id))
        do { _ = try await second.loadCalendarEventOptions(for:post,includeShared:true);XCTFail() } catch { }
        XCTAssertEqual(CalendarProtocol.writes,1)
    }
    func testPrivateReviewCannotSilentlyBecomeSharedAndGetCannotRedirectAlias() async throws {
        let model = try await model(),options = try await model.loadCalendarEventOptions(for:post),value = draft(options.calendars[0])
        CalendarProtocol.acl = ["DSM_USER":[["name":"new-peer"]],"DSM_GROUP":[]]
        do { _ = try await model.createCalendarEvent(value,post:post,snapshot:options);XCTFail() } catch { }
        XCTAssertEqual(CalendarProtocol.writes,0);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
        CalendarProtocol.acl = ["DSM_USER":[],"DSM_GROUP":[]]
        var redirected = CalendarProtocol.calendar;redirected["cal_id"] = "other-alias"
        CalendarProtocol.freshCalendars["own"] = redirected
        do { _ = try await model.createCalendarEvent(value,post:post,snapshot:options);XCTFail() } catch { }
        XCTAssertEqual(CalendarProtocol.writes,0);XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testPrivateCalendarRouteRequiresOwnedUnsharedDestinationAndKnownEmptyACL() async throws {
        let api = try await api(), cal = try await api.calendars()[0]
        _ = try await api.privateCalendar(cal, owner: "synthetic")
        for acl: [String: Any] in [["DSM_USER": [["name": "other"]], "DSM_GROUP": []], ["DSM_USER": [], "DSM_GROUP": [], "NEW_TYPE": []], ["DSM_USER": []]] {
            CalendarProtocol.acl = acl
            do { _ = try await api.privateCalendar(cal, owner: "synthetic"); XCTFail("Sharing was accepted") } catch { }
        }
        CalendarProtocol.acl = ["DSM_USER": [], "DSM_GROUP": []]
        for patch: [String: Any] in [["original_ug_name": "other"], ["cal_privilege": "RO"], ["cal_public_sharing_id": "public"]] {
            CalendarProtocol.calendar.merge(patch) { _, new in new }
            do { _ = try await api.privateCalendar(cal, owner: "synthetic"); XCTFail("Unsafe calendar accepted") } catch { }
            CalendarProtocol.resetCalendar()
        }
        XCTAssertEqual(CalendarProtocol.writes, 0)
    }
    func testCreateUsesEmptyAttendeesAndRemindersAndCanonicalReadbackWithoutChangingChat() async throws {
        let model = try await model(), options = try await model.loadCalendarEventOptions(for: post)
        model.draft = "Keep unsent"
        let result = try await model.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options)
        XCTAssertEqual(result.summary, "Synthetic event"); XCTAssertTrue(result.participant.isEmpty)
        XCTAssertEqual(CalendarProtocol.writes, 1); XCTAssertEqual(CalendarProtocol.eventReads, 1)
        XCTAssertEqual(CalendarProtocol.lastCreate?["participant"], "[]"); XCTAssertEqual(CalendarProtocol.lastCreate?["notify_setting"], "[]")
        XCTAssertNil(CalendarProtocol.lastCreate?["need_invite_response"])
        XCTAssertFalse(model.calendarBusy); XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
        XCTAssertEqual(model.draft, "Keep unsent"); XCTAssertEqual(model.selection, 93)
    }
    func testSharingOrPreferenceChangesBeforeCreatePreventDispatch() async throws {
        let model = try await model(), options = try await model.loadCalendarEventOptions(for: post), d = draft(options.calendars[0])
        CalendarProtocol.acl["DSM_GROUP"] = [["name": "other"]]
        do { _ = try await model.createCalendarEvent(d, post: post, snapshot: options); XCTFail("New share ignored") } catch { }
        CalendarProtocol.acl = ["DSM_USER": [], "DSM_GROUP": []]; CalendarProtocol.enabled = false
        do { _ = try await model.createCalendarEvent(d, post: post, snapshot: options); XCTFail("Disabled preference ignored") } catch { }
        XCTAssertEqual(CalendarProtocol.writes, 0); XCTAssertTrue(model.uncertainCalendarPosts.isEmpty)
    }
    func testUnconfirmedCreationBlocksRepeatingEvenAfterRefreshingOptions() async throws {
        let model = try await model(), options = try await model.loadCalendarEventOptions(for: post), d = draft(options.calendars[0]); CalendarProtocol.mismatch = true
        do { _ = try await model.createCalendarEvent(d, post: post, snapshot: options); XCTFail("Mismatch confirmed") } catch { }
        XCTAssertTrue(model.uncertainCalendarPosts.contains(post.id))
        do { _ = try await model.createCalendarEvent(d, post: post, snapshot: options); XCTFail("Repeated create") } catch { }
        do { _ = try await model.loadCalendarEventOptions(for: post); XCTFail("Uncertain state forgotten") } catch { }
        XCTAssertEqual(CalendarProtocol.writes, 1); XCTAssertFalse(model.calendarBusy)
    }
    func testLostPermissionsAndOldAccountSnapshotCannotCreate() async throws {
        let model = try await model(), options = try await model.loadCalendarEventOptions(for: post), d = draft(options.calendars[0])
        let channels = model.channels; model.channels = []
        do { _ = try await model.createCalendarEvent(d, post: post, snapshot: options); XCTFail("Lost channel accepted") } catch { }
        model.channels = channels; model.signOutLocally()
        do { _ = try await model.createCalendarEvent(d, post: post, snapshot: options); XCTFail("Old account accepted") } catch { }
        XCTAssertEqual(CalendarProtocol.writes, 0)
    }
    func testCancellationAfterDispatchCannotRetryOrReadOldResult() async throws {
        let model = try await model(), options = try await model.loadCalendarEventOptions(for: post), started = expectation(description: "Event dispatched")
        CalendarProtocol.hold = true; CalendarProtocol.onWrite = { started.fulfill() }
        let action = Task { try await model.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options) }
        await fulfillment(of: [started], timeout: 2); action.cancel(); CalendarProtocol.held?.finish(["success": true, "data": CalendarProtocol.event]); CalendarProtocol.held = nil
        do { _ = try await action.value; XCTFail("Cancelled create published") } catch { }
        XCTAssertTrue(model.uncertainCalendarPosts.contains(post.id)); XCTAssertEqual(CalendarProtocol.eventReads, 0); XCTAssertFalse(model.calendarBusy)
    }
    func testSignOutAfterDispatchDoesNotReadBackIntoNewAccount() async throws {
        let model = try await model(), options = try await model.loadCalendarEventOptions(for: post), started = expectation(description: "Event dispatched")
        CalendarProtocol.hold = true; CalendarProtocol.onWrite = { started.fulfill() }
        let action = Task { try await model.createCalendarEvent(draft(options.calendars[0]), post: post, snapshot: options) }
        await fulfillment(of: [started], timeout: 2); model.signOutLocally(); CalendarProtocol.held?.finish(["success": true, "data": CalendarProtocol.event]); CalendarProtocol.held = nil
        do { _ = try await action.value; XCTFail("Old result published") } catch is CancellationError { }
        XCTAssertEqual(CalendarProtocol.eventReads, 0); XCTAssertFalse(model.calendarBusy); XCTAssertNil(model.calendarDetection)
    }
}

private final class CalendarProtocol: URLProtocol {
    static var calendar: [String: Any] = [:], acl: [String: Any] = [:], event: [String: Any] = [:]
    static var extraCalendars:[[String:Any]] = []
    static var extraUsers:[[String:Any]] = []
    static var freshCalendars:[String:[String:Any]] = [:]
    static var enabled = true, mismatch = false, hold = false
    static var eventPatch: [String: Any] = [:]
    static var writes = 0, eventReads = 0
    static var preferenceWrites = 0,refusePreference = false,holdPreference = false
    static var lastPreferencePatch:[String:String]?
    static var lastCreate: [String: String]?
    static var listKind: String?
    static var taskPatch: [String: Any] = [:], task: [String: Any] = [:]
    static var taskWrites = 0
    static var lastTaskCreate: [String: String]?, taskReadID: String?
    static var held: CalendarProtocol?
    static var onWrite: (() -> Void)?
    static var onNextPreferenceRead: ((CalendarProtocol) -> Void)?
    static func resetCalendar() { calendar = ["cal_id": "own", "original_cal_id": "original", "cal_displayname": "My private calendar", "original_ug_name": "synthetic", "cal_privilege": "RW", "cal_type": "event", "cal_public_sharing_id": "", "is_hidden_in_list": false] }
    static func reset() { extraUsers = [];extraCalendars = [];freshCalendars = [:];eventPatch = [:]; preferenceWrites = 0;refusePreference = false;holdPreference = false;lastPreferencePatch = nil;resetCalendar(); acl = ["DSM_USER": [], "DSM_GROUP": []]; event = [:]; enabled = true; mismatch = false; hold = false; writes = 0; eventReads = 0; lastCreate = nil; held = nil; onWrite = nil
        listKind = nil; taskPatch = [:]; task = [:]; taskWrites = 0; lastTaskCreate = nil; taskReadID = nil
        onNextPreferenceRead = nil
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let name = request.url!.lastPathComponent
        if name == "SYNO.API.Info" {
            let names = ["SYNO.Chat.User", "SYNO.Chat.Channel", "SYNO.Chat.Misc", "SYNO.Chat.User.Preference", "SYNO.Cal.Cal", "SYNO.Cal.Sharing", "SYNO.Cal.Setting", "SYNO.Cal.Event", "SYNO.Cal.Todo"]
            finish(["success": true, "data": Dictionary(uniqueKeysWithValues: names.map { ($0, ["path": "entry.cgi", "minVersion": 1, "maxVersion": 5, "requestFormat": "JSON"] as [String: Any]) })]); return
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream { stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 2048); while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n)) } }
        var q = URLComponents(); q.percentEncodedQuery = String(decoding: data, as: UTF8.self)
        let fields = Dictionary((q.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        if name == "SYNO.Chat.User" { finish(["success": true, "data": ["users": [["user_id": 10, "username": "synthetic", "nickname": "Synthetic", "type": "human", "human_type": "dsm"]]+Self.extraUsers]]); return }
        if name == "SYNO.Chat.Channel" { finish(["success": true, "data": ["channels": [["channel_id": 93, "name": "Peter", "type": "anonymous", "encrypted": false, "unread": 0, "is_joined": true]]]]); return }
        if name == "SYNO.Chat.Misc" { finish(["success": true, "data": ["acls": []]]); return }
        if name == "SYNO.Chat.User.Preference",fields["method"] == "set" {
            Self.preferenceWrites += 1;Self.lastPreferencePatch = fields
            if !Self.refusePreference { Self.enabled = fields["calendar_enable"] == "true" }
            if Self.holdPreference { Self.held = self;Self.onWrite?();return }
            finish(["success":true,"data":[:]]);return
        }
        if name == "SYNO.Chat.User.Preference" {
            if let hold = Self.onNextPreferenceRead {
                Self.onNextPreferenceRead = nil
                hold(self)
            } else { finish(["success": true, "data": ["preferences": ["calendar_enable": Self.enabled]]]) }
            return
        }
        if name == "SYNO.Cal.Cal" {
            if fields["method"] == "list" { Self.listKind = fields["cal_type"] }
            let id = fields["cal_id"].flatMap { try? JSONDecoder().decode(String.self,from:Data($0.utf8)) }
            let calendars = [Self.calendar]+Self.extraCalendars
            let current = id.flatMap { Self.freshCalendars[$0] ?? calendars.first(where:{ $0["cal_id"] as? String == id }) } ?? Self.calendar
            let payload:[String:Any] = fields["method"] == "list" ? ["list":calendars] : current
            finish(["success": true, "data": payload]); return
        }
        if name == "SYNO.Cal.Sharing" {
            let id = fields["cal_id"].flatMap { try? JSONDecoder().decode(String.self,from:Data($0.utf8)) } ?? "own"
            finish(["success":true,"data":[id:Self.acl]]);return
        }
        if name == "SYNO.Cal.Setting" { finish(["success": true, "data": ["time_zone": "Europe/London"]]); return }
        if name == "SYNO.Cal.Todo", fields["method"] == "create" {
            Self.taskWrites += 1
            Self.lastTaskCreate = fields
            Self.task = ["evt_id": 541, "owner_name": "synthetic"]
            for (key, value) in fields where !["api","method","version"].contains(key) {
                Self.task[key] = try! JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
            }
            finish(["success": true, "data": ["evt_id": 541]])
            return
        }
        if name == "SYNO.Cal.Todo", fields["method"] == "get" {
            Self.taskReadID = fields["evt_id"]
            finish(["success": true, "data": Self.task.merging(Self.taskPatch) { _, new in new }])
            return
        }
        if name == "SYNO.Cal.Event", fields["method"] == "create" {
            Self.writes += 1; Self.lastCreate = fields
            Self.event = ["evt_id": 1234, "participant": [], "notify_setting": [], "is_repeat_evt": false]
            for key in ["original_cal_id", "summary", "dtstart", "dtend", "is_all_day", "tz_id", "description", "is_repeat_evt", "repeat_setting", "location_info", "notify_setting", "participant"] where fields[key] != nil { Self.event[key] = try! JSONSerialization.jsonObject(with: Data(fields[key]!.utf8), options: .fragmentsAllowed) }
            if Self.hold { Self.held = self; Self.onWrite?(); return }
            finish(["success": true, "data": Self.event]); return
        }
        if name == "SYNO.Cal.Event", fields["method"] == "get" { Self.eventReads += 1; var e = Self.event;e.merge(Self.eventPatch) { _,new in new }; if Self.mismatch { e["summary"] = "Changed elsewhere" }; finish(["success": true, "data": e]); return }
        finish(["success": false, "error": ["code": 102]])
    }
    func finish(_ value: [String: Any]) { let data = try! JSONSerialization.data(withJSONObject: value); client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed); client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self) }
    override func stopLoading() { }
}
