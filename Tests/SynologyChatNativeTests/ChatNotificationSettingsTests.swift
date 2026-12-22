import AppKit
import XCTest
import UserNotifications
@testable import SynologyChatNative

@MainActor final class ChatNotificationSettingsTests:XCTestCase {
    override func setUp() { super.setUp();PreferenceProtocol.reset() }
    private func api() async throws -> ChatAPIClient {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [PreferenceProtocol.self]
        let api = try ChatAPIClient(session:.init(baseURL:URL(string:"https://preferences.invalid")!,sid:"synthetic",synoToken:"synthetic"),network:URLSession(configuration:config));try await api.discover();return api
    }
    private func model() async throws -> NativeChatPreviewModel {
        let model = NativeChatPreviewModel(client:try await api(),restoreNotificationPreference:false);model.connected = true;model.liveStatus = .live
        addTeardownBlock { @MainActor in model.signOutLocally() };return model
    }
    func testAbsentDisabledTimesHaveOfficialDefaultsWithoutWritingThemAndMidnightIsPreserved() async throws {
        let settings = try await api().notificationSettings();var draft = ChatNotificationSettingsDraft(settings)
        XCTAssertEqual(draft.start,64800);XCTAssertEqual(draft.end,32400);XCTAssertTrue(try draft.patch(from:settings).isEmpty)
        PreferenceProtocol.preferences["snooze_schedule_start"] = 0
        let midnight = try await api().notificationSettings();XCTAssertEqual(ChatNotificationSettingsDraft(midnight).start,0)
        draft.scheduleEnabled = true;draft.start = 0
        let patch = try draft.patch(from:settings);XCTAssertNotNil(patch["snooze_schedule_start"])
    }
    func testScheduleValidationAllowsOvernightButRejectsEqualOrNonHalfHourTimes() async throws {
        let source = try await api().notificationSettings();var draft = ChatNotificationSettingsDraft(source);draft.scheduleEnabled = true
        XCTAssertNoThrow(try draft.patch(from:source))
        for pair in [(0,0),(-1800,3600),(3600,86400),(900,3600)] { draft.start = pair.0;draft.end = pair.1;XCTAssertThrowsError(try draft.patch(from:source)) }
    }
    func testUnchangedLegacyScheduleIsNotRewrittenByAlertEdits() async throws {
        PreferenceProtocol.preferences["snooze_schedule_enable"] = true;PreferenceProtocol.preferences["snooze_schedule_start"] = 900;PreferenceProtocol.preferences["snooze_schedule_end"] = 3600
        let model = try await model(),source = try await model.loadNotificationSettings();var draft = ChatNotificationSettingsDraft(source.settings);draft.mute = true
        _ = try await model.saveNotificationSettings(original:source,draft:draft)
        XCTAssertNil(PreferenceProtocol.lastPatch?["snooze_schedule_start"]);XCTAssertEqual(PreferenceProtocol.lastPatch?["notification_mute"],"true")
    }
    func testDirtyPatchWritesOnlyChangedFieldsAndDisabledScheduleKeepsStoredTimes() async throws {
        let model = try await model(),source = try await model.loadNotificationSettings();model.selection = 93;model.draft = "Unsent draft";var draft = ChatNotificationSettingsDraft(source.settings);draft.showMessage = false
        let updated = try await model.saveNotificationSettings(original:source,draft:draft)
        XCTAssertFalse(updated.settings.notification_showmessage);XCTAssertEqual(model.selection,93);XCTAssertEqual(model.draft,"Unsent draft")
        XCTAssertEqual(PreferenceProtocol.lastPatch?["notification_showmessage"],"false");XCTAssertNil(PreferenceProtocol.lastPatch?["snooze"]);XCTAssertNil(PreferenceProtocol.lastPatch?["snooze_schedule_start"])
        XCTAssertEqual(PreferenceProtocol.lastPatch?["version"],"4");XCTAssertEqual(PreferenceProtocol.lastPatch?["api"],"SYNO.Chat.User.Preference")
        var schedule = ChatNotificationSettingsDraft(updated.settings);schedule.scheduleEnabled = true;_ = try await model.saveNotificationSettings(original:updated,draft:schedule)
        let enabled = try await model.loadNotificationSettings();var disabled = ChatNotificationSettingsDraft(enabled.settings);disabled.scheduleEnabled = false
        let after = try await model.saveNotificationSettings(original:enabled,draft:disabled)
        XCTAssertEqual(after.settings.snooze_schedule_start,64800);XCTAssertEqual(after.settings.snooze_schedule_end,32400);XCTAssertNil(PreferenceProtocol.lastPatch?["snooze_schedule_start"])
    }
    func testManualPauseUsesFreshServerTimeAndResumeWritesZero() async throws {
        let model = try await model(),source = try await model.loadNotificationSettings()
        PreferenceProtocol.offset = 7200
        let before = Date().timeIntervalSince1970*1000
        let paused = try await model.setNotificationSnooze(minutes:20,original:source)
        XCTAssertEqual(Double(paused.settings.snooze)-before,8_400_000,accuracy:500)
        XCTAssertNil(PreferenceProtocol.lastPatch?["snooze_schedule_enable"])
        let resumed = try await model.setNotificationSnooze(minutes:0,original:paused);XCTAssertEqual(resumed.settings.snooze,0)
    }
    func testRemoteChangedFieldRejectsButUnrelatedPreferencesArePreserved() async throws {
        let model = try await model(),source = try await model.loadNotificationSettings();var draft = ChatNotificationSettingsDraft(source.settings);draft.showMessage = false
        PreferenceProtocol.preferences["notification_showmessage"] = false
        do { _ = try await model.saveNotificationSettings(original:source,draft:draft);XCTFail("Stale preference overwrote") } catch let error as ChatPreferenceUpdateFailure { XCTAssertFalse(error.uncertain) }
        XCTAssertEqual(PreferenceProtocol.writes,0)
        PreferenceProtocol.preferences["notification_showmessage"] = true;PreferenceProtocol.preferences["notification_mute"] = true
        let after = try await model.saveNotificationSettings(original:source,draft:draft)
        XCTAssertTrue(after.settings.notification_mute);XCTAssertNil(PreferenceProtocol.lastPatch?["notification_mute"])
    }
    func testIgnoredWriteRequiresAuthoritativeRefreshBeforeAnotherMutation() async throws {
        let model = try await model(),source = try await model.loadNotificationSettings();PreferenceProtocol.ignoreWrite = true
        do { _ = try await model.setNotificationSnooze(minutes:20,original:source);XCTFail("Ignored pause confirmed") } catch let error as ChatPreferenceUpdateFailure { XCTAssertTrue(error.uncertain) }
        XCTAssertTrue(model.notificationPreferencesNeedRefresh)
        do { _ = try await model.setNotificationSnooze(minutes:20,original:source);XCTFail("Uncertain pause repeated") } catch { }
        XCTAssertEqual(PreferenceProtocol.writes,1)
        let refreshed = try await model.loadNotificationSettings();XCTAssertFalse(model.notificationPreferencesNeedRefresh)
        PreferenceProtocol.ignoreWrite = false;_ = try await model.setNotificationSnooze(minutes:20,original:refreshed)
        XCTAssertEqual(PreferenceProtocol.writes,2)
    }
    func testSignOutAfterDispatchCannotPublishPreferenceReadback() async throws {
        let model = try await model(),source = try await model.loadNotificationSettings(),started = expectation(description:"Preference held")
        PreferenceProtocol.holdWrite = true;PreferenceProtocol.onWrite = { started.fulfill() }
        let action = Task { try await model.setNotificationSnooze(minutes:20,original:source) }
        await fulfillment(of:[started],timeout:2);let reads = PreferenceProtocol.reads;model.signOutLocally();PreferenceProtocol.held?.finish(["success":true]);PreferenceProtocol.held = nil
        do { _ = try await action.value;XCTFail("Old account preferences published") } catch is CancellationError { }
        XCTAssertEqual(PreferenceProtocol.reads,reads);XCTAssertFalse(model.notificationPreferencesBusy)
    }
    func testCancellationAfterDispatchKeepsRefreshRequired() async throws {
        let model = try await model(),source = try await model.loadNotificationSettings(),started = expectation(description:"Preference held")
        PreferenceProtocol.holdWrite = true;PreferenceProtocol.onWrite = { started.fulfill() }
        let action = Task { try await model.setNotificationSnooze(minutes:20,original:source) }
        await fulfillment(of:[started],timeout:2);action.cancel();PreferenceProtocol.held?.finish(["success":true]);PreferenceProtocol.held = nil
        do { _ = try await action.value;XCTFail("Cancelled pause confirmed") } catch { }
        XCTAssertTrue(model.notificationPreferencesNeedRefresh);XCTAssertEqual(PreferenceProtocol.writes,1)
    }
    private func settle(_ condition:@escaping ()->Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertTrue(condition())
    }
    func testQuickPauseReadsBeforeWritingAndPublishesPauseAndResume() async throws {
        let model = try await model();PreferenceProtocol.offset = 7200
        XCTAssertNil(model.snooze.status)
        await model.pauseNotifications(minutes:60)
        let status = try XCTUnwrap(model.snooze.status)
        XCTAssertTrue(status.temporary);XCTAssertFalse(status.quietHours)
        // The end is shown on this Mac's clock even when the server clock differs.
        XCTAssertEqual(try XCTUnwrap(status.until).timeIntervalSinceNow,3600,accuracy:5)
        XCTAssertEqual(PreferenceProtocol.writes,1);XCTAssertFalse(model.snooze.changing)
        await model.pauseNotifications(minutes:0)
        XCTAssertNil(model.snooze.status);XCTAssertEqual(PreferenceProtocol.writes,2)
        await model.pauseNotifications(minutes:0)
        XCTAssertEqual(PreferenceProtocol.writes,2,"Nothing to resume, nothing to write")
    }
    func testUnconfirmedQuickPauseIsReportedAndNeverRepeated() async throws {
        let model = try await model();PreferenceProtocol.ignoreWrite = true;model.draft = "Unsent"
        await model.pauseNotifications(minutes:20)
        XCTAssertEqual(PreferenceProtocol.writes,1);XCTAssertNotNil(model.snooze.failure);XCTAssertEqual(model.error,model.snooze.failure)
        let reads = PreferenceProtocol.reads
        try await settle { PreferenceProtocol.reads > reads }
        XCTAssertNil(model.snooze.status);XCTAssertNotNil(model.snooze.failure)
        XCTAssertTrue(model.notificationPreferencesNeedRefresh,"A background read must not settle the uncertain change")
        XCTAssertEqual(PreferenceProtocol.writes,1)
    }
    func testOwnUserUpdateReadsPauseFromAnotherDeviceAndSignOutClearsIt() async throws {
        let model = try await model()
        PreferenceProtocol.preferences["snooze"] = Int64((Date().timeIntervalSince1970+3600)*1000)
        model.handleLiveEvent(.init(name:"client.user.update",payload:.object(["user_id":.integer(999)])))
        try await Task.sleep(nanoseconds:400_000_000);XCTAssertNil(model.snooze.status)
        model.handleLiveEvent(.init(name:"client.user.update",payload:.null))
        try await settle { model.snooze.status != nil }
        XCTAssertEqual(PreferenceProtocol.writes,0)
        model.signOutLocally();XCTAssertNil(model.snooze.status);XCTAssertFalse(model.canChangeSnooze)
    }
    func testSignOutDuringQuickPauseLeavesNoPauseOrErrorBehind() async throws {
        let model = try await model(),started = expectation(description:"Pause held")
        PreferenceProtocol.holdWrite = true;PreferenceProtocol.onWrite = { started.fulfill() }
        let action = Task { await model.pauseNotifications(minutes:20) }
        await fulfillment(of:[started],timeout:2);XCTAssertFalse(model.canChangeSnooze)
        model.signOutLocally();PreferenceProtocol.held?.finish(["success":true]);PreferenceProtocol.held = nil
        await action.value
        XCTAssertNil(model.snooze.status);XCTAssertNil(model.snooze.failure);XCTAssertNil(model.error);XCTAssertFalse(model.snooze.changing)
    }
    func testMenuBarPauseOffersThreeDurationsAndResumeOnlyWhilePaused() async throws {
        _ = NSApplication.shared
        let model = try await model(),controls = NativeMenuBarSnooze(model:model),menu = try XCTUnwrap(controls.makeItem().submenu)
        var descriptions:[String?] = [];controls.observe { descriptions.append($0) }
        XCTAssertEqual(menu.items.map(\.title),["20 minutes","1 hour","4 hours"])
        XCTAssertTrue(menu.items.allSatisfy { controls.validateMenuItem($0) })
        menu.performActionForItem(at:0)
        try await settle { model.snooze.status != nil && !model.snooze.changing }
        controls.menuNeedsUpdate(menu)
        XCTAssertTrue(try XCTUnwrap(menu.items.first).title.hasPrefix("Notifications paused until "))
        XCTAssertEqual(menu.items.last?.title,"Resume now");XCTAssertEqual(descriptions.count,2);XCTAssertNil(try XCTUnwrap(descriptions.first))
        menu.performActionForItem(at:menu.items.count-1)
        try await settle { model.snooze.status == nil }
        model.connected = false;controls.menuNeedsUpdate(menu)
        XCTAssertFalse(menu.items.contains { controls.validateMenuItem($0) })
    }
    func testLiveNotificationNamesTheSenderAndAFailedThumbnailStillDelivers() async throws {
        var submitted:[UNNotificationRequest] = [];let delivered = expectation(description:"Both delivered");delivered.expectedFulfillmentCount = 2
        let notifications = NativeChatNotifications(submit:{ submitted.append($0);delivered.fulfill() },authorize:{ true })
        let model = NativeChatPreviewModel(client:try await api(),restoreNotificationPreference:false,notifications:notifications,notificationDefaults:nil)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        model.connected = true;model.liveStatus = .live
        model.directory = [try JSONDecoder().decode(ChatUser.self,from:Data(#"{"user_id":6,"username":"ann.l","nickname":"Ann","type":"human"}"#.utf8))]
        model.channels = [try JSONDecoder().decode(ChatChannel.self,from:Data(#"{"channel_id":93,"name":"Plans","type":"private","encrypted":false,"unread":1}"#.utf8))]
        // The model has no signed-in user here, so route the same post through the message builder it uses.
        notifications.activateAccount(scope:String(repeating:"a",count:64));await notifications.enable()
        for (id,extra) in [(201,#""type":"normal","message":"Hello @u:6""#),(202,#""type":"file","message":"Sketch","file_props":{"name":"plan.png","is_image":true}"#)] {
            let payload = try JSONDecoder().decode(ChatJSON.self,from:Data("{\"post\":{\"post_id\":\(id),\"channel_id\":93,\"creator_id\":6,\"create_at\":1000,\(extra)}}".utf8))
            let message = try XCTUnwrap(ChatNotificationMessage.make(event:.init(name:"client.notification.create",payload:payload),
                preferences:.init(notification_showmessage:true,notification_browser_active:true,notification_mute:false),currentUserID:10,visibleChannelID:nil,channelTitle:model.title(model.channels[0]),
                sender:{ model.notificationSender($0) },titleNamesSender:{ model.notificationTitleNames($0.creator_id,in:model.channels[0]) },mentionNames:model.mentionNames))
            XCTAssertEqual(message.showsImage,id == 202)
            let image = message.showsImage ? await NativeNotificationImage.load { () -> Data in throw ChatAPIError.connection } : nil
            XCTAssertNil(image);notifications.deliver(message,image:image)
        }
        await fulfillment(of:[delivered],timeout:2)
        XCTAssertEqual(submitted.map(\.content.body),["Ann: Hello @ann.l","Ann shared a file: plan.png · Sketch"])
        XCTAssertEqual(Set(submitted.map(\.content.title)),["Plans"])
    }
    func testScheduleEventsRefreshTheOpenListWithoutReadingChannels() async throws {
        let model = try await model()
        for name in ["client.post.schedule.set","client.post.schedule.delete"] {
            let revision = model.scheduleRevision
            model.handleLiveEvent(.init(name:"client.broadcast",payload:.object(["type":.string(String(name.dropFirst(7))),"data":.object(["channel_id":.integer(93),"cronjob_id":.integer(4)])])))
            XCTAssertNotEqual(model.scheduleRevision,revision,name)
        }
    }
    func testInvalidDurationAndUnexpectedPreferenceCannotWrite() async throws {
        let model = try await model(),source = try await model.loadNotificationSettings(),api = try await api()
        for minutes in [-1,1,Int.max] { do { _ = try await model.setNotificationSnooze(minutes:minutes,original:source);XCTFail("Invalid duration sent") } catch { } }
        for patch:[String:ChatParameter] in [["password":.string("synthetic")],["notification_mute":.string("true")],["snooze":.integer(-1)],["snooze_schedule_enable":.bool(true)],["snooze_schedule_enable":.bool(true),"snooze_schedule_start":.integer(0),"snooze_schedule_end":.integer(0)]] { do { try await api.setNotificationSettings(patch);XCTFail("Invalid patch sent") } catch { } }
        XCTAssertEqual(PreferenceProtocol.writes,0)
    }
    func testSnoozeFieldsDecodeAndSuppressActualNotificationUntilExpiry() throws {
        let prefs = try JSONDecoder().decode(ChatNotificationPreferences.self,from:Data(#"{"notification_showmessage":true,"notification_browser_active":true,"notification_mute":false,"snooze":2000000,"snooze_schedule_enable":false}"#.utf8))
        XCTAssertEqual(prefs.snooze,2_000_000)
        let payload = try JSONDecoder().decode(ChatJSON.self,from:Data(#"{"post":{"post_id":200,"channel_id":93,"creator_id":6,"type":"normal","message":"Synthetic","create_at":1000}}"#.utf8))
        let event = ChatLiveEvent(name:"client.notification.create",payload:payload)
        XCTAssertNil(ChatNotificationMessage.make(event:event,preferences:prefs,currentUserID:10,visibleChannelID:nil,channelTitle:"Peter",now:Date(timeIntervalSince1970:1000)))
        XCTAssertNotNil(ChatNotificationMessage.make(event:event,preferences:prefs,currentUserID:10,visibleChannelID:nil,channelTitle:"Peter",now:Date(timeIntervalSince1970:2000)))
    }
    func testQuietHoursUseAccountTimezoneAndOvernightBoundaries() throws {
        var prefs = ChatNotificationPreferences(notification_showmessage:true,notification_browser_active:true,notification_mute:false,snooze:0,snooze_schedule_enable:true,snooze_schedule_start:64800,snooze_schedule_end:32400)
        let zone = TimeZone(identifier:"America/New_York")!,formatter = ISO8601DateFormatter()
        for (iso,paused) in [("2026-10-18T21:59:59Z",false),("2026-10-18T22:00:00Z",true),("2026-10-19T12:59:59Z",true),("2026-10-19T13:00:00Z",false),("2026-11-01T05:30:00Z",true),("2026-11-01T06:30:00Z",true)] { XCTAssertEqual(prefs.pausesAlerts(at:formatter.date(from:iso)!,timeZone:zone),paused) }
        XCTAssertTrue(prefs.pausesAlerts(at:Date(),timeZone:nil))
        prefs.snooze_schedule_start = 32400;prefs.snooze_schedule_end = 61200
        XCTAssertTrue(prefs.pausesAlerts(at:formatter.date(from:"2026-10-19T14:00:00Z")!,timeZone:zone))
        XCTAssertFalse(prefs.pausesAlerts(at:formatter.date(from:"2026-10-19T22:00:00Z")!,timeZone:zone))
        prefs.snooze_schedule_enable = false;prefs.snooze = 2_000_000
        XCTAssertTrue(prefs.pausesAlerts(at:Date(timeIntervalSince1970:1000),timeZone:nil));XCTAssertFalse(prefs.pausesAlerts(at:Date(timeIntervalSince1970:2000),timeZone:nil))
    }
}

private final class PreferenceProtocol:URLProtocol {
    static let initial:[String:Any] = ["notification_showmessage":true,"notification_browser_active":true,"notification_mute":false,"snooze":0,"snooze_schedule_enable":false]
    static var preferences = initial
    static var writes = 0,reads = 0
    static var offset:TimeInterval = 0
    static var ignoreWrite = false,holdWrite = false
    static var lastPatch:[String:String]?
    static var held:PreferenceProtocol?
    static var onWrite:(()->Void)?
    static func reset() { preferences = initial;writes = 0;reads = 0;offset = 0;ignoreWrite = false;holdWrite = false;lastPatch = nil;held = nil;onWrite = nil }
    override class func canInit(with request:URLRequest)->Bool { true }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        if request.url!.path.contains("SYNO.API.Info") { finish(["success":true,"data":Dictionary(uniqueKeysWithValues:["SYNO.Chat.User.Preference","SYNO.Chat.Misc"].map { ($0,["path":"entry.cgi","minVersion":1,"maxVersion":4,"requestFormat":"JSON"] as [String:Any]) })]);return }
        var data = request.httpBody ?? Data()
        if data.isEmpty,let stream = request.httpBodyStream { stream.open();defer { stream.close() };var buffer = [UInt8](repeating:0,count:2048);while stream.hasBytesAvailable { let n = stream.read(&buffer,maxLength:buffer.count);if n <= 0 { break };data.append(contentsOf:buffer.prefix(n)) } }
        var query = URLComponents();query.percentEncodedQuery = String(decoding:data,as:UTF8.self)
        var fields = Dictionary((query.queryItems ?? []).map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,last in last });fields["api"] = request.url!.lastPathComponent
        if fields["api"] == "SYNO.Chat.Misc" { finish(["success":true,"data":["time":(Date().timeIntervalSince1970+Self.offset)*1000]]);return }
        if fields["method"] == "set" {
            Self.writes += 1;Self.lastPatch = fields
            if !Self.ignoreWrite { for (key,value) in fields where Self.initial[key] != nil || key.hasPrefix("snooze_schedule_") { if let decoded = try? JSONSerialization.jsonObject(with:Data(value.utf8),options:.fragmentsAllowed) { Self.preferences[key] = decoded } } }
            if Self.holdWrite { Self.held = self;Self.onWrite?();return };finish(["success":true]);return
        }
        Self.reads += 1;finish(["success":true,"data":["preferences":Self.preferences]])
    }
    func finish(_ value:[String:Any]) { let data = try! JSONSerialization.data(withJSONObject:value);client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self) }
    override func stopLoading() { }
}
