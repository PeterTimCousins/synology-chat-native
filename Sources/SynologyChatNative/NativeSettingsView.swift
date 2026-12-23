import ServiceManagement
import SwiftUI

enum NativeSettingsCategory: String, CaseIterable {
    case general, appearance, notifications, messages, language
    var title: String {
        switch self {
        case .general: return NativeLocalizedStrings.text("General")
        case .appearance: return NativeLocalizedStrings.text("Appearance")
        case .notifications: return NativeLocalizedStrings.text("Notifications")
        case .messages: return NativeLocalizedStrings.text("Messages")
        case .language: return NativeLocalizedStrings.text("Language & time")
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintbrush"
        case .notifications: return "bell"
        case .messages: return "text.bubble"
        case .language: return "clock"
        }
    }
}

/// Every setting in one place. Changes apply at once, so there is nothing to save or cancel.
struct NativeDesktopSettingsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject var preferences: NativeDesktopPreferences
    @ObservedObject var appearancePreferences: NativeAppearancePreferences
    @ObservedObject private var interfaceLanguagePreferences: NativeInterfaceLanguagePreferences
    @Environment(\.dismiss) private var dismiss
    @State private var epoch = -1

    init(model: NativeChatPreviewModel, preferences: NativeDesktopPreferences, appearancePreferences: NativeAppearancePreferences? = nil,
         interfaceLanguagePreferences: NativeInterfaceLanguagePreferences? = nil) {
        self.model = model; self.preferences = preferences
        self.appearancePreferences = appearancePreferences ?? NativeAppearancePreferences()
        self.interfaceLanguagePreferences = interfaceLanguagePreferences ?? NativeInterfaceLanguagePreferences()
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Settings").nativeDialogTitle().padding(.horizontal, 8).padding(.bottom, 12)
                ForEach(NativeSettingsCategory.allCases, id: \.self) { row($0) }
                Spacer(minLength: 0)
            }.padding(.horizontal, 12).padding(.vertical, 18).frame(width: 190).background(NativeChatColors.surface)
            Divider().overlay(NativeChatColors.separator)
            VStack(spacing: 0) {
                HStack {
                    Text(verbatim: model.settingsCategory.title).nativeDialogTitle()
                    Spacer()
                    NativeCloseButton { dismiss() }.keyboardShortcut(.cancelAction)
                }.nativeDialogBar()
                Divider().overlay(NativeChatColors.separator)
                NativeSettingsPane { pane }.id(model.settingsCategory)
            }.frame(maxWidth: .infinity)
        }
        .frame(width: 780, height: 600).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas)
        .nativeChatAppearance().tint(NativeChatColors.accent)
        .onAppear { epoch = model.accountGeneration; model.conversationLibraryVisible = true; preferences.refreshLoginItem() }
        .onDisappear { model.conversationLibraryVisible = false }
        .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in preferences.refreshLoginItem() }
    }

    private func row(_ category: NativeSettingsCategory) -> some View {
        let selected = model.settingsCategory == category
        return Button { model.settingsCategory = category } label: {
            HStack(spacing: 8) {
                Image(systemName: category.symbol).frame(width: 18).foregroundColor(selected ? NativeChatColors.text : NativeChatColors.muted)
                Text(verbatim: category.title)
                Spacer(minLength: 0)
            }.font(.nativeInterface).padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle())
                .background(selected ? NativeChatColors.selected : .clear).clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var pane: some View {
        VStack(alignment: .leading, spacing: 20) {
            switch model.settingsCategory {
            case .general:
                NativeLoginSettings(preferences: preferences)
                NativeDownloadSettingsView(preferences: model.downloadPreferences)
                if interfaceLanguagePreferences.offersChoice(localizations: NativeLocalizedStrings.resourceBundle.localizations) {
                    NativeInterfaceLanguageSettings(preferences: interfaceLanguagePreferences)
                }
            case .appearance:
                NativeAppearanceSettingsView(model: model, preferences: appearancePreferences)
                if model.connected { NativeSidebarSettingsView(model: model); NativeNameSettingsView(model: model) }
            case .notifications: NativeNotificationSettingsView(model: model)
            case .messages:
                NativeComposerSettings()
                if model.connected { NativeCalendarPreferencesView(model: model) }
            case .language:
                if model.connected { NativeRegionalSettingsView(model: model) }
            }
            if !model.connected, model.settingsCategory != .general {
                NativeSettingsNote("Sign in to see the settings that belong to your Synology account.")
            }
        }
    }
}

/// One page of settings.
struct NativeSettingsPane<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView { content.padding(20).frame(maxWidth: .infinity, alignment: .topLeading) }
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
    }
}

private struct NativeLoginSettings: View {
    @ObservedObject var preferences: NativeDesktopPreferences
    var body: some View {
        NativeSettingsSection("On this Mac") {
            NativeSettingsSwitch("Open at login", isOn: Binding(get: { preferences.loginState.requested }, set: { value in Task { await preferences.setOpenAtLogin(value) } }))
                .disabled(preferences.changingLoginItem)
            if preferences.loginState == .requiresApproval || preferences.loginState == .unavailable {
                HStack(spacing: 12) {
                    NativeSettingsNote(verbatim: preferences.loginState.description)
                    Spacer(minLength: 0)
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(NativeDialogButtonStyle())
                }
            }
            if let error = preferences.loginError { Text(error).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true) }
            if preferences.loginState.requested {
                NativeSettingsSwitch("Start without opening the window", isOn: Binding(get: { preferences.startHiddenAtLogin }, set: { preferences.setStartHiddenAtLogin($0) }))
            }
            Divider().overlay(NativeChatColors.separator)
            NativeSettingsSwitch("Show in menu bar", isOn: Binding(get: { preferences.showMenuBarIcon }, set: { preferences.setMenuBarIcon($0) }))
            NativeSettingsNote("Closing the window keeps you connected. Choose Quit to stop the app.")
        }
    }
}

private struct NativeInterfaceLanguageSettings: View {
    @ObservedObject var preferences: NativeInterfaceLanguagePreferences
    var body: some View {
        let available = NativeInterfaceLanguagePreferences.availableLanguages(localizations: NativeLocalizedStrings.resourceBundle.localizations)
        let choices = available.contains(preferences.selection) ? available : available + [preferences.selection]
        NativeSettingsSection("App language") {
            NativeSettingsMenu("App language", selection: Binding(get: { preferences.selection }, set: { preferences.setSelection($0) }), choices: choices.map { language in
                (language, language == .system ? NativeLocalizedStrings.text("System default") : available.contains(language) ? language.nativeName : NativeLocalizedStrings.object("%@ (English fallback)", language.nativeName))
            })
            if preferences.requiresRestart {
                Label("Quit and reopen Chat Native to apply the language change.", systemImage: "arrow.clockwise").font(.nativeDetail).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
