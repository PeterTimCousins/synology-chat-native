import AppKit
import SwiftUI
import UserNotifications
import XCTest
@testable import SynologyChatNative

/// macOS can refuse notifications at any time. The app says so and resumes without changing the person's choice.
@MainActor final class NativeNotificationPermissionTests: XCTestCase {
    private final class MemoryDefaults: UserDefaults {
        var values: [String: Any] = [:]
        override func object(forKey key: String) -> Any? { values[key] }
        override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
        override func set(_ value: Bool, forKey key: String) { values[key] = value }
        override func set(_ value: Any?, forKey key: String) { values[key] = value }
    }
    private static let key = "nativePreviewNotificationsEnabled"
    private var permission = UNAuthorizationStatus.authorized
    private let defaults = MemoryDefaults()

    private func model(restores: Bool = false) -> NativeChatPreviewModel {
        let notifications = NativeChatNotifications(submit: { _ in }, authorize: { [unowned self] in permission == .authorized }, permission: { [unowned self] in permission })
        let model = NativeChatPreviewModel(restoreNotificationPreference: restores, notifications: notifications, notificationDefaults: defaults)
        model.connected = true
        return model
    }
    private func becomeActive() async throws {
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    func testRevokedAndRestoredPermissionIsFollowedWithoutAnotherClick() async throws {
        let model = model()
        await model.toggleNotifications()
        XCTAssertTrue(model.notificationsEnabled); XCTAssertFalse(model.notificationsBlocked)
        permission = .denied
        try await becomeActive()
        XCTAssertTrue(model.notificationsBlocked)
        XCTAssertTrue(model.notificationsEnabled, "The choice made in the app stays on")
        XCTAssertEqual(defaults.values[Self.key] as? Bool, true)
        permission = .authorized
        try await becomeActive()
        XCTAssertFalse(model.notificationsBlocked)
        XCTAssertTrue(model.notificationsEnabled)
    }

    func testARejectedDeliveryShowsThatMacOSIsBlocking() async throws {
        permission = .denied
        let notifications = NativeChatNotifications(submit: { _ in throw UNError(.notificationsNotAllowed) }, authorize: { true }, permission: { [unowned self] in permission })
        notifications.activateAccount(scope: String(repeating: "a", count: 64))
        await notifications.enable()
        XCTAssertFalse(notifications.isBlocked)
        var changed = false
        notifications.onPermissionChange = { changed = true }
        notifications.deliver(.init(channelID: 1, postID: 2, threadID: nil, title: "Synthetic", body: "Synthetic", sound: false))
        for _ in 0..<100 where !changed { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(changed); XCTAssertTrue(notifications.isBlocked); XCTAssertTrue(notifications.isEnabled)
    }

    func testStartingWhileMacOSBlocksKeepsTheSavedChoiceAndResumes() async throws {
        defaults.values[Self.key] = true
        permission = .denied
        let model = model()
        await model.toggleNotifications(restoreOnly: true)
        XCTAssertTrue(model.notificationsBlocked)
        XCTAssertEqual(defaults.values[Self.key] as? Bool, true)
        permission = .authorized
        try await becomeActive()
        XCTAssertFalse(model.notificationsBlocked); XCTAssertTrue(model.notificationsEnabled)
    }

    func testTurningOffWhileBlockedIsThePersonsOwnChoice() async throws {
        permission = .denied
        let model = model()
        await model.toggleNotifications()
        XCTAssertTrue(model.notificationsBlocked)
        await model.toggleNotifications()
        XCTAssertFalse(model.notificationsEnabled); XCTAssertFalse(model.notificationsBlocked)
        XCTAssertEqual(defaults.values[Self.key] as? Bool, false)
        permission = .authorized
        try await becomeActive()
        XCTAssertFalse(model.notificationsEnabled, "Permission alone does not switch notifications on")
    }

    /// Signing in asks once, inside the app, whether to notify about new messages.
    private func signIn(_ notifications: NativeChatNotifications) async throws -> NativeChatPreviewModel {
        let server = SessionTestServer()
        SessionTestProtocol.server = server
        let model = NativeChatPreviewModel(restoreNotificationPreference: true, makeClient: { session in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SessionTestProtocol.self]
            return try ChatAPIClient(session: session, network: URLSession(configuration: config))
        }, makeLiveConnection: { session, version in
            ChatLiveConnection(session: session, version: version, makeSocket: { _ in SessionTestSocket(greeting: nil) })
        }, notifications: notifications, notificationDefaults: defaults)
        await server.connect(model)
        addTeardownBlock { @MainActor in model.signOutLocally() }
        return model
    }
    private func asks(_ model: NativeChatPreviewModel) -> NativeSessionNotice? { model.sessionNotices.first { $0.kind == .notifications } }

    func testANewPersonIsToldOnceThatNotificationsAreOff() async throws {
        func notifications() -> NativeChatNotifications { NativeChatNotifications(submit: { _ in }, authorize: { true }, permission: { .authorized }) }
        let first = try await signIn(notifications())
        let notice = try XCTUnwrap(asks(first))
        XCTAssertNil(defaults.values[Self.key], "Nothing is decided for the person")
        first.dismissNotice(notice.id)
        XCTAssertEqual(defaults.values[Self.key] as? Bool, false)
        let second = try await signIn(notifications())
        XCTAssertNil(asks(second), "No is an answer"); XCTAssertFalse(second.notificationsEnabled)
        defaults.values = [:]
        let third = try await signIn(notifications())
        await third.toggleNotifications()
        XCTAssertTrue(third.notificationsEnabled); XCTAssertNil(asks(third)); XCTAssertEqual(defaults.values[Self.key] as? Bool, true)
        let fourth = try await signIn(notifications())
        XCTAssertNil(asks(fourth)); XCTAssertTrue(fourth.notificationsEnabled)
    }
    func testWaitingForTheAnswerToMacOSIsShown() async throws {
        var answer: CheckedContinuation<Bool, Never>?
        let model = NativeChatPreviewModel(restoreNotificationPreference: false, notifications: NativeChatNotifications(submit: { _ in },
            authorize: { await withCheckedContinuation { answer = $0 } }, permission: { .authorized }), notificationDefaults: defaults)
        model.connected = true
        let turnOn = Task { await model.toggleNotifications() }
        for _ in 0..<100 where answer == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(model.notificationsAwaitMacOS); XCTAssertFalse(model.notificationsEnabled)
        try XCTUnwrap(answer).resume(returning: true)
        await turnOn.value
        XCTAssertFalse(model.notificationsAwaitMacOS); XCTAssertTrue(model.notificationsEnabled)
    }

    func testSettingsLinkNamesThisApp() {
        XCTAssertEqual(NativeNotificationPermission.settingsURL(bundleID: "com.example.chat").absoluteString,
                       "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.example.chat")
    }

    func testSettingsExplainTheBlockAndOfferSystemSettings() async throws {
        permission = .denied
        for style in [ChatAppearanceStyle.light, .dark] {
            let model = model()
            await model.toggleNotifications()
            let view = NativeNotificationSettingsView(model: model).environment(\.nativeChatStyle, style).preferredColorScheme(style.colorScheme)
            let image = try await renderEvidence(view, name: "notifications-blocked-\(style.rawValue)", width: 650, height: 680)
            XCTAssertEqual(image.size.width, 650)
            await model.toggleNotifications()
        }
    }
}
