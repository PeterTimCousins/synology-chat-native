#if DEBUG
import Foundation

/// A separate Foundation-only process verifies default argument routing after
/// capture. It exits before NSApplication, menus, models or saved sessions.
@MainActor enum NativeInterfaceLanguageLaunchProbe {
    static func run(output:URL)->Bool {
        do {
            guard !FileManager.default.fileExists(atPath:output.path),NativeInterfaceLanguageRuntime.current == .system else { return false }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-language-launch-"+UUID().uuidString+".bundle")
            defer { try? FileManager.default.removeItem(at:root) }
            let resources = root.appendingPathComponent("Contents/Resources")
            try FileManager.default.createDirectory(at:resources,withIntermediateDirectories:true)
            try PropertyListSerialization.data(fromPropertyList:["CFBundleIdentifier":"synthetic.launch."+UUID().uuidString,"CFBundlePackageType":"BNDL","CFBundleDevelopmentRegion":"en"],format:.xml,options:0).write(to:root.appendingPathComponent("Contents/Info.plist"))
            let key = "The server returned an unexpected response."
            let codeKey = "Synology Chat returned error %lld."
            for (language,values) in [("en",[key:key,codeKey:codeKey,"Enable notifications":"Enable notifications"]),("de",[key:"synthetic German response",codeKey:"%1$lld: synthetic German code","Enable notifications":"synthetic German notifications"])] {
                let folder = resources.appendingPathComponent(language+".lproj")
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
                try PropertyListSerialization.data(fromPropertyList:values,format:.xml,options:0).write(to:folder.appendingPathComponent("Localizable.strings"))
            }
            guard let bundle = Bundle(url:root),
                  NativeInterfaceLanguagePreferences.forLaunch(native:false,defaults:nil) == nil,
                  let preferences = NativeInterfaceLanguagePreferences.forLaunch(native:true,defaults:nil,preferredLanguages:["de-DE"]),
                  preferences.activeLanguage == .german,NativeInterfaceLanguageRuntime.shared.capture(preferences.activeLanguage) else { return false }
            preferences.setSelection(.english)
            let notifications = NativeChatNotifications(bundle:bundle)
            let presented = NativeInterfaceLanguageRuntime.current.presentationLocale(regionalLocale:Locale(identifier:"en_GB"))
            guard preferences.requiresRestart,preferences.activeLanguage == .german,
                  presented.region?.identifier == "GB",presented.language.languageCode?.identifier == "de",
                  !NativeInterfaceLanguageRuntime.shared.capture(.english),
                  NativeLocalizedStrings.text(key,bundle:bundle) == "synthetic German response",
                  NativeLocalizedStrings.text(key,language:.english,bundle:bundle) == key,
                  ChatAPIError.invalidResponse.message(bundle:bundle) == "synthetic German response",
                  ChatAPIError.server(4_000_001).message(bundle:bundle) == "4000001: synthetic German code",
                  ChatTransferError(interfaceKey:"The server returned an unexpected response.").localizedMessage(bundle:bundle) == "synthetic German response",
                  ChatTransferError(message:key).localizedMessage(bundle:bundle) == key,
                  notifications.status == "synthetic German notifications",
                  NativeMenuText(native:true,language:NativeInterfaceLanguageRuntime.current,bundle:bundle).text(key) == "synthetic German response",
                  NativeMenuText(native:false,language:NativeInterfaceLanguageRuntime.current,bundle:bundle).text(key) == key else { return false }
            let report:[String:Any] = ["synthetic_only":true,"normal_startup_invoked":false,"app_defaults_domain_accessed":false,"active_language":"ger","pending_selection":"enu","restart_required":true,"second_capture_rejected":true,"default_helper_API_transfer_notification_menu_routing":true,"explicit_language_override":true,"raw_error_preserved":true,"numeric_code":4000001,"wrapper_menu_verbatim":true]
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output,options:.withoutOverwriting)
            return true
        } catch { return false }
    }
}
#endif
