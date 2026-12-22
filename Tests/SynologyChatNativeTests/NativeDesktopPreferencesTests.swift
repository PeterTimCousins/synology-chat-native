import XCTest
import AppKit
import SwiftUI
@testable import SynologyChatNative

@MainActor final class NativeDesktopPreferencesTests: XCTestCase {
    func testLanguageSettingsRenderPendingRestartWithoutLoginOrAccountEffects() async throws {
        _ = NSApplication.shared
        let service = FakeLoginItem(),preferences = NativeDesktopPreferences(loginItem:service)
        let language = NativeInterfaceLanguagePreferences(preferredLanguages:["de-DE"])
        let model = NativeChatPreviewModel(restoreNotificationPreference:false,notificationDefaults:nil)
        let root = NSHostingView(rootView:NativeDesktopSettingsView(model:model,preferences:preferences,interfaceLanguagePreferences:language).environment(\.locale,Locale(identifier:"en")))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:600,height:600),styleMask:[],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false;window.contentView = root
        addTeardownBlock { @MainActor in window.contentView = nil;window.close() }
        func settle() async throws {
            for _ in 0..<12 { try await Task.sleep(nanoseconds:15_000_000);root.layoutSubtreeIfNeeded() }
        }
        func capture() throws -> Data {
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in:root.bounds))
            root.cacheDisplay(in:root.bounds,to:bitmap)
            return try XCTUnwrap(bitmap.representation(using:.png,properties:[:]))
        }
        try await settle();let before = try capture()
        language.setSelection(.english)
        try await settle();let pending = try capture()
        XCTAssertNotEqual(before,pending);XCTAssertEqual(root.bounds.size,NSSize(width:600,height:600))
        XCTAssertTrue(language.requiresRestart);XCTAssertEqual(language.activeLanguage,.german)
        XCTAssertTrue(service.requests.isEmpty);XCTAssertFalse(model.connected);XCTAssertFalse(window.isVisible)
        if let path = ProcessInfo.processInfo.environment["NATIVE_LANGUAGE_LAYOUT_EVIDENCE"] {
            let directory = URL(fileURLWithPath:path,isDirectory:true)
            XCTAssertFalse(FileManager.default.fileExists(atPath:directory.path))
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
            try before.write(to:directory.appendingPathComponent("before.png"),options:.withoutOverwriting)
            try pending.write(to:directory.appendingPathComponent("restart-required.png"),options:.withoutOverwriting)
        }
    }
    func testMenuBarUnreadDescriptionUsesPluralCatalogAndKeepsBadgeContract() {
        XCTAssertEqual(NativeMenuBarController.unreadDescription(0,language:.english),"Synology Chat")
        XCTAssertEqual(NativeMenuBarController.unreadDescription(1,language:.english),"Synology Chat · 1 unread message")
        XCTAssertEqual(NativeMenuBarController.unreadDescription(2,language:.english),"Synology Chat · 2 unread messages")
        XCTAssertEqual(NativeMenuBarController.unreadLabel(100),"99+")
    }
    private func defaults() throws -> UserDefaults {
        let suite = temporaryPreferences("native-desktop-tests-")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }; return defaults
    }
    func testInitializationReadsSystemRatherThanSavedLoginFlagAndDoesNotRegister() throws {
        let defaults = try defaults(); defaults.set(true,forKey:"openAtLogin")
        let service = FakeLoginItem(); let preferences = NativeDesktopPreferences(defaults:defaults,loginItem:service)
        XCTAssertEqual(preferences.loginState,.disabled); XCTAssertTrue(service.requests.isEmpty)
        service.state = .enabled; preferences.refreshLoginItem(); XCTAssertEqual(preferences.loginState,.enabled)
        service.state = .disabled; preferences.refreshLoginItem(); XCTAssertEqual(preferences.loginState,.disabled)
    }
    func testSuccessfulEnableAndDisableReadBackActualStateWithoutPersistingLoginFlag() async throws {
        let defaults = try defaults(), service = FakeLoginItem(), preferences = NativeDesktopPreferences(defaults:defaults,loginItem:service)
        await preferences.setOpenAtLogin(true); XCTAssertEqual(preferences.loginState,.enabled)
        await preferences.setOpenAtLogin(false); XCTAssertEqual(preferences.loginState,.disabled)
        XCTAssertEqual(service.requests,[true,false]); XCTAssertNil(preferences.loginError)
        XCTAssertFalse(preferences.changingLoginItem); XCTAssertNil(defaults.object(forKey:"openAtLogin"))
    }
    func testRequiresApprovalRemainsPendingAndCanBeCancelledWithoutRegisteringAgain() async {
        let service = FakeLoginItem(); service.result = .requiresApproval
        let preferences = NativeDesktopPreferences(loginItem:service)
        await preferences.setOpenAtLogin(true); XCTAssertEqual(preferences.loginState,.requiresApproval)
        XCTAssertTrue(preferences.loginState.requested); XCTAssertNotEqual(preferences.loginState,.enabled)
        await preferences.setOpenAtLogin(true); XCTAssertEqual(service.requests,[true])
        service.result = nil; await preferences.setOpenAtLogin(false)
        XCTAssertEqual(service.requests,[true,false]); XCTAssertEqual(preferences.loginState,.disabled)
    }
    func testRegistrationErrorKeepsSystemStateAndSanitizesError() async {
        let service = FakeLoginItem(); service.failure = NSError(domain:"private-path-and-credential",code:1)
        let preferences = NativeDesktopPreferences(loginItem:service)
        await preferences.setOpenAtLogin(true)
        XCTAssertEqual(preferences.loginState,.disabled); XCTAssertFalse(preferences.changingLoginItem)
        XCTAssertNotNil(preferences.loginError); XCTAssertFalse(preferences.loginError!.contains("credential"))
        service.failure = nil; await preferences.setOpenAtLogin(true)
        XCTAssertEqual(preferences.loginState,.enabled); XCTAssertNil(preferences.loginError)
    }
    func testUnregisterErrorCannotPretendItemWasDisabled() async {
        let service = FakeLoginItem(); service.state = .enabled; service.failure = NSError(domain:"test",code:2)
        let preferences = NativeDesktopPreferences(loginItem:service)
        await preferences.setOpenAtLogin(false)
        XCTAssertEqual(preferences.loginState,.enabled); XCTAssertNotNil(preferences.loginError)
    }
    func testSuccessWithoutEnabledReadbackDoesNotClaimEnabled() async {
        let service = FakeLoginItem(); service.result = .unavailable
        let preferences = NativeDesktopPreferences(loginItem:service)
        await preferences.setOpenAtLogin(true)
        XCTAssertEqual(preferences.loginState,.unavailable); XCTAssertFalse(preferences.loginState.requested)
    }
    func testExternalChangeBeforeActionAvoidsRedundantRegistration() async {
        let service = FakeLoginItem(), preferences = NativeDesktopPreferences(loginItem:service)
        service.state = .enabled; await preferences.setOpenAtLogin(true)
        XCTAssertEqual(preferences.loginState,.enabled); XCTAssertTrue(service.requests.isEmpty)
    }
    func testConcurrentToggleCannotRaceUnregisterWithOutstandingRegistration() async {
        let service = FakeLoginItem(); service.hold = true
        let preferences = NativeDesktopPreferences(loginItem:service)
        let started = expectation(description:"Service request started"); service.started = { started.fulfill() }
        let first = Task { await preferences.setOpenAtLogin(true) }
        await fulfillment(of:[started],timeout:2)
        XCTAssertTrue(preferences.changingLoginItem)
        await preferences.setOpenAtLogin(false); preferences.refreshLoginItem()
        XCTAssertEqual(service.requests,[true]); XCTAssertEqual(preferences.loginState,.disabled)
        service.release(); await first.value
        XCTAssertEqual(preferences.loginState,.enabled); XCTAssertFalse(preferences.changingLoginItem)
    }
    func testMenuBarPreferencePersistsOnlyWithinOwnDefaultsAndDoesNotTouchLogin() throws {
        let defaults = try defaults(), other = try self.defaults(), service = FakeLoginItem()
        let preferences = NativeDesktopPreferences(defaults:defaults,loginItem:service)
        XCTAssertFalse(preferences.showMenuBarIcon)
        preferences.setMenuBarIcon(true)
        XCTAssertTrue(NativeDesktopPreferences(defaults:defaults,loginItem:service).showMenuBarIcon)
        XCTAssertFalse(NativeDesktopPreferences(defaults:other,loginItem:service).showMenuBarIcon)
        preferences.setMenuBarIcon(false)
        XCTAssertFalse(NativeDesktopPreferences(defaults:defaults,loginItem:service).showMenuBarIcon)
        XCTAssertTrue(service.requests.isEmpty)
    }
}
extension NativeDesktopPreferencesTests {
    func testHiddenStartIsOffByDefaultPersistsAndDoesNotTouchLoginItem() throws {
        let defaults = try defaults(), service = FakeLoginItem(), preferences = NativeDesktopPreferences(defaults:defaults,loginItem:service)
        XCTAssertFalse(preferences.startHiddenAtLogin)
        preferences.setStartHiddenAtLogin(true)
        XCTAssertTrue(NativeDesktopPreferences(defaults:defaults,loginItem:service).startHiddenAtLogin)
        XCTAssertTrue(service.requests.isEmpty)
    }
    func testOnlyALoginItemLaunchEventCountsAsOpenedAtLogin() {
        func launch(_ id:Int,_ data:Int?)->NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass:AEEventClass(kCoreEventClass),eventID:AEEventID(id),targetDescriptor:nil,returnID:AEReturnID(kAutoGenerateReturnID),transactionID:AETransactionID(kAnyTransactionID))
            if let data { event.setParam(NSAppleEventDescriptor(enumCode:OSType(data)),forKeyword:AEKeyword(keyAEPropData)) }
            return event
        }
        XCTAssertTrue(NativeDesktopPreferences.isLoginLaunch(launch(Int(kAEOpenApplication),Int(keyAELaunchedAsLogInItem))))
        XCTAssertFalse(NativeDesktopPreferences.isLoginLaunch(launch(Int(kAEOpenApplication),nil)))
        XCTAssertFalse(NativeDesktopPreferences.isLoginLaunch(launch(Int(kAEReopenApplication),Int(keyAELaunchedAsLogInItem))))
        XCTAssertFalse(NativeDesktopPreferences.isLoginLaunch(nil))
    }
    func testMenuBarIconShowsPauseOnlyWithoutUnreadMessages() {
        XCTAssertEqual(NativeMenuBarController.symbol(unread:0,paused:true),"bell.slash")
        XCTAssertEqual(NativeMenuBarController.symbol(unread:2,paused:true),"bubble.left.and.bubble.right")
        XCTAssertEqual(NativeMenuBarController.symbol(unread:0,paused:false),"bubble.left.and.bubble.right")
        XCTAssertNotNil(NSImage(systemSymbolName:"bell.slash",accessibilityDescription:nil))
    }
    func testDockClickOpensAClosedChatBesideAnotherVisibleWindow() {
        // An archive or attachment window is visible, but the chat is closed.
        XCTAssertTrue(AppDelegate.reopensPrimaryWindow(standalone:true,chatVisible:false,hasVisibleWindows:true))
        XCTAssertTrue(AppDelegate.reopensPrimaryWindow(standalone:true,chatVisible:false,hasVisibleWindows:false))
        XCTAssertFalse(AppDelegate.reopensPrimaryWindow(standalone:true,chatVisible:true,hasVisibleWindows:true))
        XCTAssertTrue(AppDelegate.reopensPrimaryWindow(standalone:false,chatVisible:false,hasVisibleWindows:false))
        XCTAssertFalse(AppDelegate.reopensPrimaryWindow(standalone:false,chatVisible:false,hasVisibleWindows:true))
    }
    func testHelpMenuOpensTheOfficialPageThroughTheAppDelegate() throws {
        let delegate = AppDelegate(), menu = MenuBuilder.makeHelpMenu(titles:.init(native:true,language:.english,bundle:nil),delegate:delegate)
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(menu.title,"Help");XCTAssertEqual(item.title,"Synology Chat Help")
        XCTAssertTrue(item.target === delegate);XCTAssertTrue(delegate.responds(to:item.action))
        XCTAssertEqual(MenuBuilder.helpPage.host,"www.synology.com")
    }
}
@MainActor private final class FakeLoginItem: NativeLoginItemService {
    var state: NativeLoginItemState = .disabled
    var requests: [Bool] = []
    var failure: Error?
    var result: NativeLoginItemState?
    var hold = false
    var started: (() -> Void)?
    var continuation: CheckedContinuation<Void,Never>?
    func setEnabled(_ enabled: Bool) async throws {
        requests.append(enabled); started?()
        if hold { await withCheckedContinuation { continuation = $0 } }
        if let failure { throw failure }
        state = result ?? (enabled ? .enabled : .disabled)
    }
    func release() { continuation?.resume(); continuation = nil }
}
