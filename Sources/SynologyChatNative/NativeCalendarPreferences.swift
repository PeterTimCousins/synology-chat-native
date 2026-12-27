import SwiftUI

struct NativeCalendarPreferenceSnapshot {
    let enabled:Bool
    let accountGeneration:Int
}

struct NativeCalendarPreferencesView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @StateObject private var setting = NativeAccountSetting<NativeCalendarPreferenceSnapshot, Bool> { $0.enabled }

    var body: some View {
        NativeSettingsSection("Dates in messages") {
            if let enabled = setting.value {
                NativeSettingsSwitch("Turn dates into calendar links", isOn: Binding(get: { enabled }, set: setting.set))
                NativeSettingsNote("Click a date to create an event. You review the event before it is saved.")
            }
            NativeAccountSettingStatus(setting: setting)
        }
        .onAppear { setting.start(load: model.loadCalendarDetectionPreference, save: { try await model.saveCalendarDetectionPreference($1, original: $0) }, unseen: model.unsavedSettingNotice()) }
        .onDisappear { setting.stop() }
    }
}
