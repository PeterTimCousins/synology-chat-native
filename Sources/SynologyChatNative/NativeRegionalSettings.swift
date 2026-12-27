import SwiftUI

struct NativeRegionalSettingsView: View {
    struct Choices: Equatable { var language, dateFormat, timeFormat, zone: String }
    @ObservedObject var model: NativeChatPreviewModel
    @StateObject private var setting = NativeAccountSetting<ChatRegionalSnapshot, Choices> {
        .init(language: $0.personal.language, dateFormat: $0.personal.dateFormat, timeFormat: $0.personal.timeFormat, zone: $0.selectedTimeZone)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let snapshot = setting.snapshot, let choices = setting.value {
                NativeSettingsSection("Dates and times") {
                    menu("Date format", \.dateFormat, choices, [("system", NativeLocalizedStrings.text("Server default"))] + ChatRegionalDisplay.dateFormats.map { ($0, Self.dateLabel($0)) })
                    menu("Time format", \.timeFormat, choices, [("system", NativeLocalizedStrings.text("Server default")), ("h:i a", NativeLocalizedStrings.text("12-hour (03:04 pm)")), ("H:i", NativeLocalizedStrings.text("24-hour (15:04)"))])
                    NativeSettingsNote(verbatim: NativeLocalizedStrings.object("Example: %@", preview(snapshot, choices)))
                }
                NativeSettingsSection("Synology account") {
                    menu("Time zone", \.zone, choices, [("def", NativeLocalizedStrings.text("Device default"))] + snapshot.zones.map { ($0.value, $0.display) })
                        .disabled(!snapshot.policy.allows("timezone"))
                    NativeSettingsNote(snapshot.policy.allows("timezone")
                        ? "Used for quiet hours, scheduled messages and the local time on your profile. Messages show this Mac’s time."
                        : "Your account cannot change its timezone.")
                    Divider().overlay(NativeChatColors.separator)
                    menu("Language", \.language, choices, ChatRegionalDisplay.languages)
                    NativeSettingsNote("The language of DSM and other Synology apps. Chat Native does not change.")
                }
            }
            NativeAccountSettingStatus(setting: setting)
        }
        .onAppear { setting.start(load: model.loadRegionalSettings, save: save, unseen: model.unsavedSettingNotice()) }
        .onDisappear { setting.stop() }
    }

    private func menu(_ title: String, _ key: WritableKeyPath<Choices, String>, _ choices: Choices, _ options: [(String, String)]) -> some View {
        // The server may already hold a value that this app does not list.
        let current = choices[keyPath: key]
        let listed = options.contains { $0.0 == current } ? options : options + [(current, NativeLocalizedStrings.object("Current: %@", current))]
        return NativeSettingsMenu(title, selection: Binding(get: { current }, set: { new in
            guard var changed = setting.value else { return }
            changed[keyPath: key] = new; setting.set(changed)
        }), choices: listed)
    }

    /// The time zone has a request of its own.
    private func save(_ original: ChatRegionalSnapshot, _ choices: Choices) async throws -> ChatRegionalSnapshot {
        var result = original
        var draft = ChatRegionalDraft(original.personal)
        draft.language = choices.language; draft.dateFormat = choices.dateFormat; draft.timeFormat = choices.timeFormat
        if draft != ChatRegionalDraft(original.personal) { result = try await model.saveRegionalSettings(draft, original: result) }
        if choices.zone != original.selectedTimeZone { result = try await model.saveRegionalTimeZone(choices.zone, original: result) }
        return result
    }

    static func dateLabel(_ raw: String) -> String { raw.replacingOccurrences(of: "Y", with: "YYYY").replacingOccurrences(of: "m", with: "MM").replacingOccurrences(of: "d", with: "DD") }
    private func preview(_ snapshot: ChatRegionalSnapshot, _ choices: Choices) -> String {
        var values = snapshot.personal.Personal; values["dateFormat"] = .string(choices.dateFormat); values["timeFormat"] = .string(choices.timeFormat)
        return ChatRegionalDisplay(personal: .init(Personal: values), defaults: snapshot.defaults).format(Date(timeIntervalSince1970: 1767366240))
    }
}
