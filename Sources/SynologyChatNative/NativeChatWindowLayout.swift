import AppKit
import SwiftUI

private struct NativeTitleBarInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    /// The height of the window buttons above the sidebar, or 0 where the window has its own title bar.
    var nativeTitleBarInset: CGFloat {
        get { self[NativeTitleBarInsetKey.self] }
        set { self[NativeTitleBarInsetKey.self] = newValue }
    }
}

/// The dark sidebar and one rounded page beside it.
struct NativeChatWindowLayout<Sidebar: View, Page: View>: View {
    static var widths: ClosedRange<Double> { 208...320 }
    /// The page keeps its place in the view tree while the sidebar is hidden, so its reader and message box stay as they are.
    let hidesSidebar: Bool
    let maximumSidebar: Double
    @ViewBuilder let sidebar: Sidebar
    @ViewBuilder let page: Page
    @AppStorage("nativeDesktop.sidebarWidth") private var savedWidth = 244.0
    @State private var dragStart: Double?

    static func width(_ saved: Double, maximum: Double) -> Double {
        let wanted = saved.isFinite ? min(widths.upperBound, max(widths.lowerBound, saved)) : 244
        return max(widths.lowerBound, min(wanted, maximum))
    }

    var body: some View {
        let width = Self.width(savedWidth, maximum: maximumSidebar)
        HStack(spacing: 0) {
            ZStack { if hidesSidebar { Color.clear } else { sidebar } }
                .frame(width: hidesSidebar ? NativeChatMetrics.pageMargin : width).clipped()
                .nativeSidebarAppearance()
            page
                .background(NativeChatColors.canvas)
                .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.cardRadius))
                .overlay(alignment: .leading) { if !hidesSidebar { resizeHandle(width) } }
                .padding([.vertical, .trailing], NativeChatMetrics.pageMargin)
        }.background { NativeWindowDragArea() }.background(NativeChatColors.sidebar)
    }

    private func resizeHandle(_ width: Double) -> some View {
        Color.clear.frame(width: 6).contentShape(Rectangle()).offset(x: -4)
            .onHover { ($0 ? NSCursor.resizeLeftRight : .arrow).set() }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                if dragStart == nil { dragStart = width }
                savedWidth = Self.width((dragStart ?? width) + drag.translation.width, maximum: maximumSidebar)
            }.onEnded { _ in dragStart = nil })
            .accessibilityHidden(true)
    }
}

/// Moves the window from empty space, as a title bar does, including the double-click chosen in System Settings.
struct NativeWindowDragArea: NSViewRepresentable {
    final class Area: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            guard let window, window.isMovable, !window.styleMask.contains(.fullScreen) else { return super.mouseDown(with: event) }
            guard event.clickCount == 2 else { return window.performDrag(with: event) }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
        }
    }
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) {}
}

/// One line of the sidebar above the conversations.
struct NativeSidebarItem: View {
    let title: LocalizedStringKey
    let symbol: String
    var opensMenu = false
    @State private var hovering = false
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 14)).frame(width: 20).accessibilityHidden(true)
            Text(title).font(.system(size: NativeChatMetrics.interface, weight: .medium))
            Spacer(minLength: 0)
            if opensMenu { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true) }
        }
        .foregroundColor(hovering ? NativeChatColors.text : NativeChatColors.muted)
        .padding(.horizontal, 8).frame(height: 30)
        .background(hovering ? NativeChatColors.sidebarHover : .clear, in: RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
        .contentShape(Rectangle()).onHover { hovering = $0 }
    }
}

/// How many messages want your attention.
struct NativeSidebarCount: View {
    let count: Int
    var body: some View {
        Text(verbatim: "\(count)").font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundColor(NativeChatColors.unread)
    }
}

/// Selection and hover of a conversation. The list draws its own selection below this, so a selected row is opaque.
struct NativeSidebarRowBackground: View {
    let selected: Bool
    let hovered: Bool
    var body: some View {
        ZStack {
            if selected { NativeChatColors.sidebar }
            RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius)
                .fill(selected ? NativeChatColors.sidebarSelected : hovered ? NativeChatColors.sidebarHover : .clear)
                .padding(.horizontal, 8).padding(.vertical, 1)
        }
    }
}

/// The round-cornered arrow at the end of the message box.
struct NativeComposerSendStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .bold)).frame(width: 30, height: 30)
            .foregroundColor(enabled ? NativeChatColors.onFill : NativeChatColors.muted)
            .background(enabled ? NativeChatColors.fill.opacity(configuration.isPressed ? 0.75 : 1) : NativeChatColors.elevated)
            .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
    }
}

/// Work that finishes quickly shows nothing, so opening a conversation does not flicker.
struct NativeDelayedProgress: View {
    let active: Bool
    var delay = 0.6
    var title: LocalizedStringKey?
    @State private var shown = false
    var body: some View {
        Group {
            if active, shown {
                if let title { ProgressView(title).controlSize(.regular).font(.callout) } else { ProgressView().controlSize(.small) }
            } else { Color.clear.frame(width: 0, height: 0) }
        }.task(id: active) {
            shown = false
            guard active, (try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))) != nil else { return }
            shown = true
        }
    }
}
