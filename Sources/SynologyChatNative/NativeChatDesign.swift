import AppKit
import SwiftUI

/// Shared native chat surfaces. Kept separate from the preserved wrapper's CSS.
enum NativeChatColors {
    /// `strongDark` and `strongLight` are for people who ask macOS to increase contrast.
    private static func adaptive(_ name: String, dark: (Double, Double, Double), light: (Double, Double, Double),
                                 strongDark: (Double, Double, Double)? = nil, strongLight: (Double, Double, Double)? = nil) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name("ChatNative." + name)) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua])
            let isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let strong = match == .accessibilityHighContrastDarkAqua || match == .accessibilityHighContrastAqua || NativeIncreasedContrast.shared.isOn
            let rgb = isDark ? (strong ? strongDark : nil) ?? dark : (strong ? strongLight : nil) ?? light
            return NSColor(srgbRed: rgb.0/255, green: rgb.1/255, blue: rgb.2/255, alpha: 1)
        })
    }
    /// The page that messages and dialogs sit on.
    static let canvas = adaptive("canvas", dark: (31,32,35), light: (255,255,255))
    /// The sidebar around the page. It is dark in both themes, so views in it also need `nativeSidebarAppearance()`.
    static let sidebar = adaptive("sidebar", dark: (20,20,22), light: (20,20,22))
    static let sidebarSelected = adaptive("sidebarSelected", dark: (46,46,51), light: (46,46,51), strongDark: (82,82,90), strongLight: (82,82,90))
    static let sidebarHover = adaptive("sidebarHover", dark: (33,33,37), light: (33,33,37), strongDark: (58,58,64), strongLight: (58,58,64))
    static let surface = adaptive("surface", dark: (43,44,48), light: (247,247,248))
    static let elevated = adaptive("elevated", dark: (56,57,62), light: (236,236,240))
    static let text = adaptive("text", dark: (241,241,243), light: (28,28,32))
    static let muted = adaptive("muted", dark: (168,170,179), light: (95,96,105), strongDark: (208,210,217), strongLight: (60,61,68))
    static let separator = adaptive("separator", dark: (58,59,64), light: (228,228,232), strongDark: (134,136,144), strongLight: (128,129,136))
    static let messageHover = adaptive("messageHover", dark: (38,39,43), light: (247,247,248), strongDark: (54,55,60), strongLight: (232,232,236))
    /// Links, selection and keyboard focus. Nothing else is blue.
    static let accent = adaptive("accent", dark: (124,204,248), light: (10,111,165))
    static let selected = adaptive("selected", dark: (36,68,90), light: (226,242,254), strongDark: (28,88,128), strongLight: (178,216,244))
    /// The one main action in a window.
    static let fill = adaptive("fill", dark: (239,239,241), light: (37,37,40))
    static let onFill = adaptive("onFill", dark: (27,27,31), light: (255,255,255))
    /// Status only: done or online, and something waiting for you.
    static let success = adaptive("success", dark: (108,208,150), light: (24,121,78))
    static let unread = adaptive("unread", dark: (255,213,142), light: (143,86,0))
    /// Something went wrong or needs a look. Dark enough to read on the white page.
    static let warning = adaptive("warning", dark: (244,178,104), light: (150,78,0))
    static let code = adaptive("code", dark: (240,160,120), light: (176,48,32))
}

/// A window with a fixed light or dark theme does not always say that more contrast is wanted, so this asks macOS.
final class NativeIncreasedContrast {
    static let shared = NativeIncreasedContrast()
    /// Settable for tests.
    var isOn = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    private init() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.isOn = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        }
    }
}

/// Text is 13 points for the interface and 14 for what is read. Spacing is in steps of 4.
enum NativeChatMetrics {
    static let detail: CGFloat = 12
    static let interface: CGFloat = 13
    static let reading: CGFloat = 14
    static let title: CGFloat = 16
    static let controlRadius: CGFloat = 8
    static let cardRadius: CGFloat = 12
    /// Between the page and the edge of the window.
    static let pageMargin: CGFloat = 8
}

/// The only text sizes in dialogs, settings and side panels.
extension Font {
    static let nativeDetail = Font.system(size: NativeChatMetrics.detail)
    static let nativeInterface = Font.system(size: NativeChatMetrics.interface)
    static let nativeHeading = Font.system(size: NativeChatMetrics.interface, weight: .semibold)
    static let nativeTitle = Font.system(size: NativeChatMetrics.title, weight: .semibold)
}

extension View {
    /// The name of a dialog, as large as the name of a conversation in the main window.
    func nativeDialogTitle() -> some View { font(.nativeTitle).lineLimit(1).accessibilityAddTraits(.isHeader) }

    /// The top of a dialog that has a line under it.
    func nativeDialogBar() -> some View { frame(minHeight: 30).padding(.horizontal, 20).padding(.vertical, 12) }

    /// A box around settings or details that belong together.
    func nativeCard(padding: CGFloat = 16) -> some View {
        self.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(NativeChatColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: NativeChatMetrics.cardRadius).stroke(NativeChatColors.separator))
    }
}

/// Settings under a quiet heading.
struct NativeSettingsSection<Content: View>: View {
    private let title: String
    private let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(NativeLocalizedStrings.text(title)).font(.system(size: NativeChatMetrics.detail, weight: .semibold))
                .foregroundColor(NativeChatColors.muted).padding(.horizontal, 4).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 12) { content }.nativeCard()
        }
    }
}

/// A setting that is on or off, with its switch at the end of the line.
struct NativeSettingsSwitch: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool
    init(_ title: LocalizedStringKey, isOn: Binding<Bool>) { self.title = title; _isOn = isOn }
    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(.nativeInterface).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

/// Closes a dialog, always in its top right corner.
struct NativeCloseButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "xmark") }
            .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Close").help("Close")
    }
}

struct NativeRefreshButton: View {
    var label: LocalizedStringKey = "Refresh"
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "arrow.clockwise") }
            .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel(label).help(label)
    }
}

extension View {
    /// The sidebar keeps its dark colours when the account uses the light theme.
    func nativeSidebarAppearance() -> some View {
        environment(\.colorScheme, .dark).foregroundColor(NativeChatColors.text).tint(NativeChatColors.muted)
    }
}

struct NativeMessageQuickActionStyle:ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration)->some View {
        configuration.label.font(.system(size:13,weight:.medium))
            .frame(width:28,height:28)
            .background(configuration.isPressed ? NativeChatColors.elevated : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius:6))
            .contentShape(RoundedRectangle(cornerRadius:6))
            .opacity(enabled ? 1 : 0.4)
    }
}

struct NativeToolbarButtonStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View { Surface(configuration: configuration, selected: selected) }

    private struct Surface: View {
        let configuration: Configuration
        let selected: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 14, weight: .medium))
                .frame(minWidth: 30, minHeight: 30)
                .foregroundColor(selected ? NativeChatColors.accent : hovering && enabled ? NativeChatColors.text : NativeChatColors.muted)
                .background(selected ? NativeChatColors.selected : configuration.isPressed || hovering && enabled ? NativeChatColors.elevated : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
                .contentShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

struct NativeSendButtonStyle: ButtonStyle {
    /// As tall as the dialog buttons beside it.
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 14).padding(.vertical, compact ? 6 : 8)
            .foregroundColor(enabled ? NativeChatColors.onFill : NativeChatColors.muted)
            .background(enabled ? NativeChatColors.fill.opacity(configuration.isPressed ? 0.75 : 1) : NativeChatColors.elevated)
            .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
    }
}

/// The default for buttons in sheets and side windows. A button that names its own style keeps it.
struct NativeDialogButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Surface(configuration: configuration) }

    private struct Surface: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 11).frame(minHeight: 28)
                .foregroundColor(configuration.role == .destructive ? .red : NativeChatColors.text)
                .background(NativeChatColors.elevated.opacity(configuration.isPressed ? 0.6 : 1))
                .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
                .overlay(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius).stroke(hovering && enabled ? NativeChatColors.muted.opacity(0.6) : NativeChatColors.separator))
                .contentShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

/// Dialog titles are words only. The icon stays in the code for places that show the same label in a menu.
struct NativeDialogTitleStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.title }
}

/// Actions that read as links. The system style ignores the tint and stays blue.
struct NativeLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Surface(configuration: configuration) }

    private struct Surface: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .foregroundColor(NativeChatColors.accent).underline(hovering && enabled)
                .contentShape(Rectangle())
                .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
                .onHover { inside in
                    hovering = inside
                    if enabled || !inside { (inside ? NSCursor.pointingHand : .arrow).set() }
                }
        }
    }
}

/// Text fields in sheets, in place of the grey system bezel.
struct NativeDialogFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View { Surface(field: configuration) }

    private struct Surface<Field: View>: View {
        let field: Field
        @Environment(\.isEnabled) private var enabled
        @FocusState private var focused: Bool
        var body: some View {
            field.textFieldStyle(.plain).focused($focused)
                .padding(.horizontal, 9).frame(minHeight: 28)
                .background(NativeChatColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
                .overlay(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius).stroke(focused ? NativeChatColors.accent : NativeChatColors.separator))
                .opacity(enabled ? 1 : 0.5)
        }
    }
}
extension TextFieldStyle where Self == NativeDialogFieldStyle {
    static var nativeDialog: NativeDialogFieldStyle { .init() }
}

extension View {
    /// macOS lines a checkbox up with the first line of its label. In rows with an avatar it belongs in the middle.
    func checkboxCentred() -> some View { alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 } }
}

struct NativeChatAvatar: View {
    let name: String
    var size: CGFloat = 32
    var hexColor:String? = nil
    private var initials: String {
        let words = name.split(whereSeparator: { $0.isWhitespace })
        return words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }
    /// A soft background with dark text of the same colour, or the colour the account chose with white text.
    private var colors: (background: Color, text: Color) {
        func color(_ value: UInt32) -> Color { Color(red: Double((value >> 16) & 255)/255, green: Double((value >> 8) & 255)/255, blue: Double(value & 255)/255) }
        if let hexColor, hexColor.count == 7, hexColor.first == "#", let rgb = UInt32(hexColor.dropFirst(), radix: 16) { return (color(rgb), .white) }
        let pairs: [(UInt32, UInt32)] = [(0x9FE1CB, 0x04342C), (0xF5C4B3, 0x4A1B0C), (0xCECBF6, 0x26215C), (0xB5D4F4, 0x042C53),
                                         (0xFAC775, 0x412402), (0xF4C0D1, 0x4B1528), (0xC0DD97, 0x173404), (0xD3D1C7, 0x2C2C2A)]
        // The top three bits of the product depend on every letter. The bottom ones would only depend on their sum.
        let hash = name.unicodeScalars.reduce(UInt32(5381)) { $0 &* 33 &+ $1.value }
        let pair = pairs[Int((hash &* 2_654_435_769) >> 29)]
        return (color(pair.0), color(pair.1))
    }
    var body: some View {
        Text(initials.isEmpty ? "?" : initials)
            .font(.system(size: size * 0.34, weight: .semibold))
            .foregroundColor(colors.text).frame(width: size, height: size)
            .background(colors.background).clipShape(RoundedRectangle(cornerRadius: size * 0.23))
            .accessibilityHidden(true)
    }
}
