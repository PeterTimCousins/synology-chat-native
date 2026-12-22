import AppKit
import SwiftUI

/// The button colours an integration can ask for. Synology documents green, grey, red, orange,
/// blue and teal; primary and danger are also accepted, and anything else is grey.
enum ChatBotActionStyle: String, CaseIterable {
    case primary, danger, green, grey, red, orange, blue, teal

    init(serverValue: String) {
        let name = serverValue.lowercased()
        self = name == "gray" ? .grey : Self(rawValue: name) ?? .grey
    }

    typealias RGB = (Double, Double, Double)
    /// Label colours that stay readable on their own tint, on a light and on a dark background.
    var rgb: (light: RGB, dark: RGB) {
        switch self {
        case .primary: return ((21, 113, 90), (113, 210, 183))
        case .danger, .red: return ((176, 32, 32), (255, 145, 135))
        case .green: return ((30, 104, 38), (134, 214, 132))
        case .grey: return ((84, 78, 94), (180, 186, 196))
        case .orange: return ((140, 66, 0), (255, 184, 92))
        case .blue: return ((22, 84, 180), (140, 184, 255))
        case .teal: return ((0, 98, 110), (92, 212, 226))
        }
    }
    static let tint = 0.12
    static let pressedTint = 0.18

    var color: Color {
        let rgb = rgb
        return Color(nsColor: NSColor(name: NSColor.Name("ChatNative.botAction." + rawValue)) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgb.dark : rgb.light
            return NSColor(srgbRed: value.0/255, green: value.1/255, blue: value.2/255, alpha: 1)
        })
    }
}

struct NativeBotActionButtonStyle: ButtonStyle {
    let style: ChatBotActionStyle
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 28)
            .foregroundColor(style.color)
            .background(style.color.opacity(configuration.isPressed ? ChatBotActionStyle.pressedTint : ChatBotActionStyle.tint))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(style.color.opacity(0.4)))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(enabled ? 1 : 0.6)
    }
}
