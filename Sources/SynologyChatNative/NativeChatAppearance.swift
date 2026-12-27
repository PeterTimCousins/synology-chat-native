import AppKit
import SwiftUI
import Combine
import ImageIO

enum NativeTheme: String, CaseIterable {
    case system, light, dark, account
    var title: String {
        switch self {
        case .system: return NativeLocalizedStrings.text("Match this Mac")
        case .light: return NativeLocalizedStrings.text("Light")
        case .dark: return NativeLocalizedStrings.text("Dark")
        case .account: return NativeLocalizedStrings.text("Same as Synology Chat")
        }
    }
}

/// How this Mac shows the app. Without saved preferences, as in checks, it is dark.
@MainActor final class NativeAppearancePreferences: ObservableObject {
    static let shared = NativeAppearancePreferences(defaults: .standard)
    static let key = "nativeDesktop.theme"
    /// The only choice in earlier versions: follow the account, or stay dark.
    static let earlierKey = "nativeDesktop.followAccountAppearance"
    @Published var theme: NativeTheme { didSet { defaults?.set(theme.rawValue, forKey: Self.key) } }
    @Published private(set) var macStyle = ChatAppearanceStyle.dark
    private let defaults: UserDefaults?
    private var observation: AnyCancellable?
    /// The account also has a background picture, which belongs to its theme.
    var followsAccount: Bool {
        get { theme == .account }
        set { theme = newValue ? .account : .dark }
    }
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        theme = defaults.map { defaults in
            defaults.string(forKey: Self.key).flatMap(NativeTheme.init) ?? (defaults.bool(forKey: Self.earlierKey) ? .account : .system)
        } ?? .dark
        guard defaults != nil, let app = NSApp else { return }
        observation = app.publisher(for: \.effectiveAppearance).sink { [weak self] appearance in
            let style: ChatAppearanceStyle = appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? .light : .dark
            MainActor.assumeIsolated { if self?.macStyle != style { self?.macStyle = style } }
        }
    }
    func style(account: ChatAppearanceStyle?) -> ChatAppearanceStyle {
        switch theme {
        case .system: return macStyle
        case .light: return .light
        case .dark: return .dark
        case .account: return account ?? .dark
        }
    }
}

private struct NativeChatStyleKey: EnvironmentKey { static let defaultValue = ChatAppearanceStyle.dark }
extension EnvironmentValues {
    var nativeChatStyle: ChatAppearanceStyle {
        get { self[NativeChatStyleKey.self] }
        set { self[NativeChatStyleKey.self] = newValue }
    }
}
extension ChatAppearanceStyle {
    var colorScheme: ColorScheme { self == .dark ? .dark : .light }
}
private struct NativeChatAppearanceModifier: ViewModifier {
    @Environment(\.nativeChatStyle) private var style
    func body(content: Content) -> some View { content.buttonStyle(NativeDialogButtonStyle()).textFieldStyle(.nativeDialog).tint(NativeChatColors.accent).preferredColorScheme(style.colorScheme) }
}
extension View {
    func nativeChatAppearance() -> some View { modifier(NativeChatAppearanceModifier()) }
}


struct NativeConversationWallpaper: View {
    @ObservedObject var model: NativeChatPreviewModel
    let settings: ChatAppearanceSettings?
    var behindMessages = false
    @State private var image: NSImage?
    private var identity: String { "\(model.accountGeneration):\(settings?.style.rawValue ?? "none"):\(settings?.background.rawValue ?? 0)" }
    var body: some View {
        GeometryReader { bounds in
            if let image {
                ZStack {
                    Image(nsImage: image).resizable().scaledToFill()
                    if behindMessages { NativeChatColors.canvas.opacity(0.9) }
                }.frame(width: bounds.size.width, height: bounds.size.height).clipped()
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
            .task(id: identity) {
                image = nil
                guard let settings, settings.background.rawValue != 0 else { return }
                do {
                    let bytes = try await model.loadAppearanceWallpaper(settings)
                    try Task.checkCancellation()
                    image = bytes.flatMap(NSImage.init(data:))
                } catch { /* Optional artwork never prevents reading messages. */ }
            }
    }
}

struct NativeAppearanceSettingsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject var preferences: NativeAppearancePreferences
    var body: some View {
        NativeSettingsSection("Theme") {
            NativeSettingsMenu("Appearance", selection: $preferences.theme,
                               choices: NativeTheme.allCases.filter { $0 != .account || model.connected || preferences.theme == .account }.map { ($0, $0.title) })
            if preferences.theme == .account, model.connected { NativeAccountAppearanceSettings(model: model) }
        }
    }
}

/// The theme and background that every Synology Chat app of this account shares.
private struct NativeAccountAppearanceSettings: View {
    @ObservedObject var model: NativeChatPreviewModel
    @StateObject private var setting = NativeAccountSetting<ChatAppearanceSettingsSnapshot, ChatAppearanceSettings> { $0.settings }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let value = setting.value {
                NativeSettingsMenu("Synology Chat theme", selection: Binding(get: { value.style }, set: { setting.set(.init(style: $0, background: value.background)) }),
                                   choices: [(.light, NativeTheme.light.title), (.dark, NativeTheme.dark.title)])
                Text("Conversation background").font(.nativeInterface)
                HStack(spacing: 12) {
                    ForEach(ChatAppearanceBackground.allCases, id: \.self) { background($0, value) }
                }
                NativeSettingsNote("Synology Chat on your other devices changes too.")
            }
            NativeAccountSettingStatus(setting: setting)
        }
        .onAppear { setting.start(load: model.loadAppearanceSettings, save: { try await model.saveAppearanceSettings(original: $0, desired: $1) }, unseen: model.unsavedSettingNotice()) }
        .onDisappear { setting.stop() }
    }

    private func background(_ choice: ChatAppearanceBackground, _ value: ChatAppearanceSettings) -> some View {
        let selected = value.background == choice
        return Button { setting.set(.init(style: value.style, background: choice)) } label: {
            NativeConversationWallpaper(model: model, settings: .init(style: value.style, background: choice))
                .background(NativeChatColors.canvas).frame(height: 64)
                .overlay { if choice.rawValue == 0 { Text("None").font(.nativeDetail).foregroundColor(NativeChatColors.muted) } }
                .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
                .overlay(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius).stroke(selected ? NativeChatColors.accent : NativeChatColors.separator, lineWidth: selected ? 2 : 1))
        }.buttonStyle(.plain)
            .accessibilityLabel(choice.rawValue == 0 ? NativeLocalizedStrings.text("No background") : NativeLocalizedStrings.object("Background %@", String(choice.rawValue)))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
