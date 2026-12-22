import AppKit
import SwiftUI

/// Separates the root message from its replies in both thread readers.
struct NativeThreadReplyDivider: View {
    let count: Int?

    var body: some View {
        let title = count.map { NativeLocalizedStrings.count("%lld replies", Int64($0)) }
            ?? NativeLocalizedStrings.text("Thread replies")
        HStack(spacing: 8) {
            Image(systemName: "bubble.right").accessibilityHidden(true)
            NativeChatColors.separator.frame(height: 1).accessibilityHidden(true)
            NativeDividerLabel(title: title, size: 12, color: NativeChatColors.muted).fixedSize()
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundColor(NativeChatColors.muted)
    }
}

/// A native static label stays visible to accessibility inside the standard scroll view.
struct NativeDividerLabel: NSViewRepresentable {
    let title: String
    let size: CGFloat
    let color: Color

    func makeNSView(context: Context) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: size, weight: .semibold)
        label.textColor = NSColor(color)
        label.setAccessibilityElement(true)
        label.setAccessibilityRole(.staticText)
        return label
    }

    func updateNSView(_ label: NSTextField, context: Context) {
        label.stringValue = title
    }
}
