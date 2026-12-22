import AppKit
import SwiftUI

/// A native event and accessibility target for the sticker and count drawn by the message row.
struct NativeReactionButton: NSViewRepresentable {
    let label: String
    let participants: String
    let toolTip: String
    let selected: Bool
    let enabled: Bool
    let canViewDetails: Bool
    let togglesReaction: Bool
    let activate: () -> Void
    let showDetails: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    final class Button: NSButton {
        var activate: (() -> Void)?
        var showDetails: (() -> Void)?

        @objc func press() {
            if isEnabled { activate?() }
        }

        @objc func openDetails() { showDetails?() }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, let activate else { return false }
            activate()
            return true
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.setButtonType(.momentaryPushIn)
        button.isBordered = false
        button.title = ""
        button.target = button
        button.action = #selector(Button.press)
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = menu.addItem(withTitle: NativeLocalizedStrings.text("View reaction details…"), action: #selector(Button.openDetails), keyEquivalent: "")
        item.target = button
        button.menu = menu
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.isEnabled = isEnabled && enabled
        button.activate = activate
        button.showDetails = isEnabled && canViewDetails ? showDetails : nil
        button.toolTip = toolTip
        button.setAccessibilityLabel(label)
        button.setAccessibilityValue(participants)
        button.setAccessibilitySelected(selected)
        let detailsLabel = NativeLocalizedStrings.text("View reaction details")
        button.setAccessibilityHelp(togglesReaction ? NativeLocalizedStrings.text("Add or remove your reaction") : detailsLabel)
        button.menu?.items.first?.isEnabled = button.showDetails != nil
        button.setAccessibilityCustomActions(togglesReaction && button.showDetails != nil ? [
            NSAccessibilityCustomAction(name: detailsLabel) { [weak button] in
                guard let open = button?.showDetails else { return false }
                open()
                return true
            }
        ] : [])
    }

    static func dismantleNSView(_ button: Button, coordinator: ()) {
        button.activate = nil
        button.showDetails = nil
    }
}
