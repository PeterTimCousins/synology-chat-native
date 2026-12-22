import AppKit
import WebKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let interfaceLanguagePreferences:NativeInterfaceLanguagePreferences?
    init(interfaceLanguagePreferences:NativeInterfaceLanguagePreferences? = nil) {
        self.interfaceLanguagePreferences = interfaceLanguagePreferences;super.init()
    }
    private var windowController: ChatWindowController?
    private var nativePreviewWindowController: NativeChatPreviewWindowController?
    private var nativeMenuBar: NativeMenuBarController?
    private var setupWindowController: SetupWindowController?
    private var openedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [
            Defaults.theme: Theme.modernDark.rawValue
        ])
        if NativeChatAppConfiguration.standalone {
            // The window controller registers the notification delegate before
            // AppKit can deliver a response that launched the process.
            prepareNativePreview()
            openedAtLogin = NativeDesktopPreferences.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = NativeMediaTemporaryFiles.shared
        _ = NativeSnippetTemporaryFiles.shared

        if NativeChatAppConfiguration.standalone {
            if let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
               let file = Bundle.main.url(forResource: name, withExtension: "icns"),
               let icon = NSImage(contentsOf: file) { NSApp.applicationIconImage = icon }
            nativeMenuBar = NativeMenuBarController(preferences: .shared, snooze: nativePreviewWindowController?.makeMenuBarSnooze(), show: { [weak self] in self?.openNativePreview(nil) }, settings: { [weak self] in self?.openSettings(nil) }, quit: { [weak self] in self?.quitApplication(nil) })
            openedAtLogin = openedAtLogin || NativeDesktopPreferences.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent)
            if openedAtLogin && NativeDesktopPreferences.shared.startHiddenAtLogin { nativePreviewWindowController?.startHidden() }
            else { openNativePreview(nil) }
            nativePreviewWindowController?.observeUnread { [weak self] in self?.nativeMenuBar?.updateUnread($0) }
            return
        }

        guard UserDefaults.standard.string(forKey: Defaults.chatURL)?.isEmpty == false else {
            showSetup()
            return
        }

        openChat()
    }

    func applicationWillTerminate(_ notification:Notification) {
        nativeMenuBar?.stop()
        nativePreviewWindowController?.prepareForTermination()
        NativeMediaTemporaryFiles.shared.removeAll()
        NativeSnippetTemporaryFiles.shared.removeAll()
    }

    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        nativePreviewWindowController?.confirmMessageEditExit(.quit) == false ? .terminateCancel : .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Self.reopensPrimaryWindow(standalone: NativeChatAppConfiguration.standalone,
                                     chatVisible: nativePreviewWindowController?.window?.isVisible == true, hasVisibleWindows: flag) {
            showPrimaryWindow()
        }
        return true
    }
    /// The native client also has archive and attachment windows, which must not stand in for a closed chat.
    static func reopensPrimaryWindow(standalone: Bool, chatVisible: Bool, hasVisibleWindows: Bool) -> Bool {
        standalone ? !chatVisible : !hasVisibleWindows
    }

    private func showSetup() {
        if let controller = setupWindowController {
            controller.showWindow(nil)
            return
        }

        let controller = SetupWindowController { [weak self] in
            self?.setupWindowController = nil
            self?.openChat()
        }
        controller.showWindow(nil)
        setupWindowController = controller
    }

    private func openChat() {
        if let controller = windowController {
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let controller = ChatWindowController()
        controller.showWindow(nil)
        windowController = controller
    }

    private func showPrimaryWindow() {
        if NativeChatAppConfiguration.standalone {
            openNativePreview(nil)
            return
        }
        guard UserDefaults.standard.string(forKey: Defaults.chatURL)?.isEmpty == false else {
            showSetup()
            return
        }

        openChat()
    }

    @IBAction func openSettings(_ sender: Any?) {
        if NativeChatAppConfiguration.standalone {
            openNativePreview(nil); nativePreviewWindowController?.showDesktopSettings(); return
        }
        guard let controller = windowController else { return }
        SettingsWindowController.shared.show(for: controller)
    }

    @IBAction func openChatHelp(_ sender: Any?) { NSWorkspace.shared.open(MenuBuilder.helpPage) }

    @IBAction func goHome(_ sender: Any?) {
        windowController?.loadHome()
    }

    @IBAction func goBack(_ sender: Any?) {
        windowController?.goBack()
    }

    @IBAction func goForward(_ sender: Any?) {
        windowController?.goForward()
    }

    @IBAction func reload(_ sender: Any?) {
        if NativeChatAppConfiguration.standalone { nativePreviewWindowController?.refreshMessages() }
        else { windowController?.reload() }
    }

    @IBAction func performNativeCommand(_ sender: Any?) {
        if let command = (sender as? NSMenuItem)?.representedObject as? NativeMenuCommand { nativePreviewWindowController?.perform(command) }
    }

    private func prepareNativePreview() {
        if nativePreviewWindowController == nil {
            nativePreviewWindowController = NativeChatPreviewWindowController(interfaceLanguagePreferences:interfaceLanguagePreferences)
        }
    }

    @IBAction func openNativePreview(_ sender: Any?) {
        prepareNativePreview()
        nativePreviewWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    #if DEBUG
    @IBAction func openEncryptedUIFixture(_ sender: Any?) { NativeEncryptedUIFixture.present() }
    @IBAction func stageSyntheticMedia(_ sender:Any?) { nativePreviewWindowController?.stageSyntheticMedia() }
    @IBAction func stageSyntheticAnimatedImage(_ sender:Any?) { nativePreviewWindowController?.stageSyntheticAnimatedImage() }
    @IBAction func stageSyntheticDocument(_ sender:Any?) { nativePreviewWindowController?.stageSyntheticDocument() }
    @IBAction func reviewSyntheticPastedImage(_ sender:Any?) { nativePreviewWindowController?.reviewSyntheticComposerInput(image:true) }
    @IBAction func reviewSyntheticDroppedFiles(_ sender:Any?) { nativePreviewWindowController?.reviewSyntheticComposerInput(image:false) }
    @IBAction func stageSyntheticAttachmentBatch(_ sender: Any?) { nativePreviewWindowController?.stageSyntheticAttachmentBatch() }
    @IBAction func openReadStatusFixture(_ sender: Any?) { NativeReadStatusFixture.present() }
    @IBAction func openArchiveFixture(_ sender:Any?) { NativeArchiveUIFixture.present() }
    @IBAction func openChannelRecoveryFixture(_ sender:Any?) { NativeArchiveUIFixture.present(recovery:true) }
    @IBAction func openNotificationSettingsFixture(_ sender:Any?) { NativeNotificationSettingsFixture.present() }
    @IBAction func openBotSubscriptionsFixture(_ sender: Any?) { NativeBotSubscriptionsFixture.present() }
    @IBAction func openBotAttachmentsFixture(_ sender: Any?) { NativeBotAttachmentsFixture.present() }
    @IBAction func openConversationDropFixture(_ sender:Any?) { NativeConversationDropFixture.present() }
    @IBAction func openScreenshotFixture(_ sender:Any?) { NativeScreenshotFixture.present() }
    @IBAction func openNASFilesFixture(_ sender:Any?) { NativeNASFilesFixture.present() }
    @IBAction func openDriveFilesFixture(_ sender:Any?) { NativeDriveFilesFixture.present() }
    @IBAction func openApplicationLauncherFixture(_ sender:Any?) { NativeNotificationSettingsFixture.present(launcher:true) }
    @IBAction func openRegionalSettingsFixture(_ sender:Any?) { NativeNotificationSettingsFixture.present(regional:true) }
    @IBAction func openPairedDevicesFixture(_ sender:Any?) { NativeNotificationSettingsFixture.present(devices:true) }
    @IBAction func openProfilePhotoFixture(_ sender:Any?) { NativeNotificationSettingsFixture.present(photo:true) }
    @IBAction func openProfileEditorFixture(_ sender:Any?) { NativeNotificationSettingsFixture.present(profile:true) }
    @IBAction func openManualPresenceFixture(_ sender:Any?) { NativeNotificationSettingsFixture.present(presence:true) }
    @IBAction func openRichLinksFixture(_ sender: Any?) { NativeRichLinksFixture.present() }
    @IBAction func openChannelGuestsFixture(_ sender: Any?) { NativeChannelGuestsFixture.present() }
    @IBAction func openOfficePreviewFixture(_ sender: Any?) { NativeOfficePreviewFixture.present() }
    @IBAction func openPollRecoveryFixture(_ sender:Any?) { NativePollRecoveryFixture.present() }
    @IBAction func openMediaPreviewFixture(_ sender: Any?) { NativeSearchPreviewChecks.present() }
    @IBAction func openCalendarRecoveryFixture(_ sender: Any?) { NativeCalendarRecoveryFixture.present() }
    @IBAction func openEncryptionManagementFixture(_ sender: Any?) { NativeEncryptionManagementFixture.present() }
    @IBAction func openAppearanceFixture(_ sender: Any?) { NativeAppearanceFixture.present() }
    @IBAction func toggleAppearanceFixtureSize(_ sender: Any?) { NativeAppearanceFixture.toggleSize() }
    #endif

    @IBAction func increaseNativeZoom(_ sender: Any?) { nativePreviewWindowController?.stepZoom(1) }
    @IBAction func decreaseNativeZoom(_ sender: Any?) { nativePreviewWindowController?.stepZoom(-1) }
    @IBAction func resetNativeZoom(_ sender: Any?) { nativePreviewWindowController?.resetInterfaceZoom() }
    @IBAction func toggleNativeFullScreen(_ sender: Any?) { nativePreviewWindowController?.toggleNativeFullScreen() }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(reload(_:)): return !NativeChatAppConfiguration.standalone || nativePreviewWindowController?.canRefreshMessages == true
        case #selector(performNativeCommand(_:)):
            return (menuItem.representedObject as? NativeMenuCommand).map { nativePreviewWindowController?.canPerform($0) == true } == true
        case #selector(increaseNativeZoom(_:)): return nativePreviewWindowController?.canStepZoom(1) == true
        case #selector(decreaseNativeZoom(_:)): return nativePreviewWindowController?.canStepZoom(-1) == true
        case #selector(toggleNativeFullScreen(_:)):
            menuItem.title = nativePreviewWindowController?.isNativeFullScreen == true ? NativeLocalizedStrings.text("Exit Full Screen") : NativeLocalizedStrings.text("Enter Full Screen")
            return nativePreviewWindowController?.canChangeInterfaceZoom == true
        case #selector(resetNativeZoom(_:)): return nativePreviewWindowController?.canChangeInterfaceZoom == true
        case #selector(compactNativeWindow(_:)), #selector(comfortableNativeWindow(_:)):
            return nativePreviewWindowController?.canChangeInterfaceZoom == true && nativePreviewWindowController?.isNativeFullScreen == false
        default: return true
        }
    }

    @IBAction func compactNativeWindow(_ sender: Any?) {
        openNativePreview(nil)
        nativePreviewWindowController?.setCompactSize(true)
    }

    @IBAction func comfortableNativeWindow(_ sender: Any?) {
        openNativePreview(nil)
        nativePreviewWindowController?.setCompactSize(false)
    }

    @IBAction func quitApplication(_ sender: Any?) {
        NativeApplicationQuit.request(confirm: {
            self.nativePreviewWindowController?.confirmMessageEditExit(.quit) != false
        })
    }

    @IBAction func copyDOMSnapshot(_ sender: Any?) {
        windowController?.copyDOMSnapshotToPasteboard()
    }
}
