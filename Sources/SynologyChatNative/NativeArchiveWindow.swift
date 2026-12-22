import AppKit
import Combine
import SwiftUI

enum NativeArchiveWindowTarget: Hashable {
    /// The list of every archived conversation.
    case browser
    case conversation(ChatArchiveKind, String)
}

/// The open archive windows of the signed-in account: one browser and one for each conversation.
@MainActor final class NativeArchiveWindows {
    private(set) var open: [NativeArchiveWindowTarget: NativeArchiveWindow] = [:]
    /// Sent when someone asks for an archive whose window is already open, so its list is read again.
    let revisits = PassthroughSubject<NativeArchiveWindowTarget, Never>()

    func window(for target: NativeArchiveWindowTarget, model: NativeChatPreviewModel) -> NativeArchiveWindow {
        if let existing = open[target] { return existing }
        let viewer = NativeArchiveWindow(target: target, model: model) { [weak self] in self?.open[target] = nil }
        if let previous = open.values.first?.window, let window = viewer.window {
            window.setFrameTopLeftPoint(NSPoint(x: previous.frame.minX + 24, y: previous.frame.maxY - 24))
        }
        open[target] = viewer
        return viewer
    }
    func close(_ target: NativeArchiveWindowTarget) { open[target]?.close() }
    func closeAll() { for viewer in Array(open.values) { viewer.close() } }
}

/// Reads archives beside the chat, which stays usable. It never counts as covering the conversation.
@MainActor final class NativeArchiveWindow: NSWindowController, NSWindowDelegate {
    private let didClose: () -> Void

    init(target: NativeArchiveWindowTarget, model: NativeChatPreviewModel, didClose: @escaping () -> Void) {
        self.didClose = didClose
        let single = target != .browser
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: single ? 720 : 940, height: 650),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        // An archive belongs to the signed-in session, so it must not come back at the next launch.
        window.isRestorable = false
        window.title = model.archiveWindowTitle(target)
        window.contentView = NSHostingView(rootView: AnyView(NativeArchiveWindowContent(target: target, model: model)))
        window.contentMinSize = NativeArchivesView.minimumSize(target)
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func present() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        showWindow(nil)
    }

    override func close() {
        // A sheet left open by the reader would otherwise stay on screen without its window.
        while let window, let sheet = window.attachedSheet {
            window.endSheet(sheet)
            if window.attachedSheet === sheet { break }
        }
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        // AppKit can retain the former hosting view after closing the window.
        if let host = window?.contentView as? NSHostingView<AnyView> {
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
        }
        window?.contentView = nil
        didClose()
    }
}

private struct NativeArchiveWindowContent: View {
    let target: NativeArchiveWindowTarget
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject private var appearance = NativeAppearancePreferences.shared

    init(target: NativeArchiveWindowTarget, model: NativeChatPreviewModel) { self.target = target; self.model = model }

    var body: some View {
        NativeArchivesView(model: model, window: target)
            .environment(\.nativeChatStyle, appearance.followsAccount ? model.appearanceSettings?.style ?? .dark : .dark)
            .environment(\.locale, NativeInterfaceLanguageRuntime.current.presentationLocale())
    }
}

extension NativeChatPreviewModel {
    func archiveWindowTitle(_ target: NativeArchiveWindowTarget) -> String {
        guard case .conversation(let kind, let name) = target else { return NativeLocalizedStrings.text("Archive history") }
        return archiveNameChoices([name], kind: kind, query: "").first?.title ?? name
    }
    func showArchives(_ target: NativeArchiveWindowTarget = .browser) {
        guard connected else { return }
        let revisited = archiveWindows.open[target] != nil
        archiveWindows.window(for: target, model: self).present()
        if revisited { archiveWindows.revisits.send(target) }
    }
    func showArchives(for receipt: ChatArchive) { showArchives(Self.archiveTarget(for: receipt)) }
    /// The archive list names a channel by its own name, but other conversations by a key the receipt does not hold.
    static func archiveTarget(for receipt: ChatArchive) -> NativeArchiveWindowTarget {
        let channel = receipt.props.channel
        guard let kind = channel.archiveKind, kind == .private || kind == .public, !channel.name.isEmpty else { return .browser }
        return .conversation(kind, channel.name)
    }
}
