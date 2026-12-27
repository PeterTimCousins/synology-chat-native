import SwiftUI

struct NativeSidebarSettingsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @StateObject private var setting = NativeAccountSetting<ChatSidebarSettingsSnapshot, Bool> { $0.settings.sidebar_pinning_unread }

    var body: some View {
        NativeSettingsSection("Sidebar") {
            if let pinned = setting.value {
                NativeSettingsSwitch("Keep unread conversations at the top", isOn: Binding(get: { pinned }, set: setting.set))
                NativeSettingsNote("They move to an Unread section above Starred.")
            }
            NativeAccountSettingStatus(setting: setting)
        }
        .onAppear { setting.start(load: model.loadSidebarSettings, save: { try await model.saveSidebarSettings(original: $0, pinUnread: $1) }, unseen: model.unsavedSettingNotice()) }
        .onDisappear { setting.stop() }
    }
}
