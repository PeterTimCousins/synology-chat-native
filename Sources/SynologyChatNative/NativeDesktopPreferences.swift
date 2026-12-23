import AppKit
import SwiftUI
import Combine
import ServiceManagement

@MainActor protocol NativeLoginItemService: AnyObject {
    var state: NativeLoginItemState { get }
    func setEnabled(_ enabled: Bool) async throws
}
enum NativeLoginItemState: Equatable {
    case disabled, enabled, requiresApproval, unavailable
    var requested: Bool { self == .enabled || self == .requiresApproval }
    var description: String {
        switch self {
        case .disabled: return NativeLocalizedStrings.text("Off")
        case .enabled: return NativeLocalizedStrings.text("On")
        case .requiresApproval: return NativeLocalizedStrings.text("Waiting for approval in macOS Login Items")
        case .unavailable: return NativeLocalizedStrings.text("macOS cannot find this app as a login item")
        }
    }
}
@MainActor final class NativeSystemLoginItem: NativeLoginItemService {
    var state: NativeLoginItemState {
        switch SMAppService.mainApp.status {
        case .notRegistered: return .disabled
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }
    func setEnabled(_ enabled: Bool) async throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try await SMAppService.mainApp.unregister() }
    }
}
@MainActor final class NativeDesktopPreferences: ObservableObject {
    static let shared = NativeDesktopPreferences(defaults: .standard, loginItem: NativeSystemLoginItem())
    static let menuBarKey = "nativeDesktop.showMenuBarIcon"
    static let startHiddenKey = "nativeDesktop.startHiddenAtLogin"
    @Published private(set) var startHiddenAtLogin: Bool
    @Published private(set) var showMenuBarIcon: Bool
    @Published private(set) var loginState: NativeLoginItemState
    @Published private(set) var changingLoginItem = false
    @Published private(set) var loginError: String?
    private let defaults: UserDefaults?
    private let loginItem: NativeLoginItemService
    init(defaults: UserDefaults? = nil, loginItem: NativeLoginItemService) {
        self.defaults = defaults; self.loginItem = loginItem
        showMenuBarIcon = defaults?.bool(forKey: Self.menuBarKey) ?? false
        startHiddenAtLogin = defaults?.bool(forKey: Self.startHiddenKey) ?? false
        loginState = loginItem.state
    }
    func setMenuBarIcon(_ value: Bool) {
        guard value != showMenuBarIcon else { return }
        showMenuBarIcon = value; defaults?.set(value, forKey: Self.menuBarKey)
    }
    func setStartHiddenAtLogin(_ value: Bool) {
        guard value != startHiddenAtLogin else { return }
        startHiddenAtLogin = value; defaults?.set(value, forKey: Self.startHiddenKey)
    }
    /// macOS marks the launch event when it opens the app as a login item.
    static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventClass == AEEventClass(kCoreEventClass) && event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }
    func refreshLoginItem() { guard !changingLoginItem else { return }; loginState = loginItem.state }
    func setOpenAtLogin(_ enabled: Bool) async {
        guard !changingLoginItem else { return }
        loginState = loginItem.state; loginError = nil
        guard enabled != loginState.requested else { return }
        changingLoginItem = true
        defer { loginState = loginItem.state; changingLoginItem = false }
        do { try await loginItem.setEnabled(enabled) }
        catch { loginError = NativeLocalizedStrings.text("macOS could not change Open at Login. Check Login Items in System Settings and try again.") }
    }
}

@MainActor final class NativeMenuBarController: NSObject {
    private var item: NSStatusItem?
    private var observation: AnyCancellable?
    private let show: () -> Void
    private let settings: () -> Void
    private let quit: () -> Void
    private var unread = 0
    private let snooze: NativeMenuBarSnooze?
    private var snoozed: String?
    init(preferences: NativeDesktopPreferences, snooze: NativeMenuBarSnooze? = nil, show: @escaping () -> Void, settings: @escaping () -> Void, quit: @escaping () -> Void) {
        self.show = show; self.settings = settings; self.quit = quit
        self.snooze = snooze
        super.init()
        snooze?.observe { [weak self] in guard let self else { return }; snoozed = $0; updateUnread(unread) }
        observation = preferences.$showMenuBarIcon.removeDuplicates().sink { [weak self] in self?.setVisible($0) }
    }
    private func setVisible(_ visible: Bool) {
        if visible, item == nil {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            for (title, action) in [("Show Synology Chat", #selector(showChat)), ("Settings…", #selector(showSettings)), ("Quit Synology Chat", #selector(quitChat))] {
                let entry = menu.addItem(withTitle: NativeLocalizedStrings.text(title), action: action, keyEquivalent: ""); entry.target = self
            }
            if let snooze { menu.insertItem(snooze.makeItem(), at: 1) }
            item?.menu = menu; updateUnread(unread)
        } else if !visible, let existing = item { NSStatusBar.system.removeStatusItem(existing); item = nil }
    }
    static func unreadLabel(_ count: Int) -> String { count > 0 ? count > 99 ? "99+" : String(count) : "" }
    static func unreadDescription(_ count:Int,language:NativeInterfaceLanguage = NativeInterfaceLanguageRuntime.current,bundle:Bundle? = nil)->String {
        guard count > 0 else { return "Synology Chat" }
        let resources = bundle ?? NativeLocalizedStrings.resourceBundle
        let unread = NativeLocalizedStrings.count("%lld unread messages",Int64(count),language:language,bundle:resources)
        return NativeLocalizedStrings.object("Synology Chat · %@",unread,language:language,bundle:resources)
    }
    /// Unread messages keep the usual icon; otherwise the icon shows a pause.
    static func symbol(unread: Int, paused: Bool) -> String { paused && unread <= 0 ? "bell.slash" : "bubble.left.and.bubble.right" }
    func updateUnread(_ count: Int) {
        unread = max(0, count)
        let image = NSImage(systemSymbolName: Self.symbol(unread: unread, paused: snoozed != nil), accessibilityDescription: "Synology Chat")
        image?.isTemplate = true; item?.button?.image = image
        item?.button?.title = Self.unreadLabel(unread)
        item?.button?.imagePosition = .imageLeading
        item?.button?.toolTip = [Self.unreadDescription(unread), snoozed].compactMap { $0 }.joined(separator: "\n")
        item?.button?.setAccessibilityLabel(item?.button?.toolTip)
    }
    @objc private func showChat() { show() }
    @objc private func showSettings() { settings() }
    @objc private func quitChat() { quit() }
    func stop() { observation?.cancel(); observation = nil; setVisible(false) }
    deinit { if let item { NSStatusBar.system.removeStatusItem(item) } }
}
