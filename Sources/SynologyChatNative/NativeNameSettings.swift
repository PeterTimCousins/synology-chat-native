import SwiftUI

struct NativeNameSettingsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @StateObject private var setting = NativeAccountSetting<ChatNameSettingsSnapshot, ChatNameFormat> { $0.settings.prefer_user_name_format }

    var body: some View {
        NativeSettingsSection("Names") {
            if let format = setting.value {
                NativeSettingsMenu("Show people by", selection: Binding(get: { format }, set: setting.set),
                                   choices: [ChatNameFormat.nickname, .username].map { ($0, $0.title) })
                if let user = model.directory.first(where: { $0.user_id == model.userID }) {
                    NativeSettingsNote(verbatim: NativeLocalizedStrings.object("You appear as %@.", format.display(user)))
                }
            }
            NativeAccountSettingStatus(setting: setting)
        }
        .onAppear { setting.start(load: model.loadNameSettings, save: { try await model.saveNameSettings(original: $0, format: $1) }, unseen: model.unsavedSettingNotice()) }
        .onDisappear { setting.stop() }
    }
}
