import SwiftUI

/// The open thread beside its conversation, with an edge that can be dragged.
struct NativeThreadPanel<Thread: View>: View {
    static var widths: ClosedRange<Double> { 320...640 }
    static var usualWidth: Double { 400 }
    /// The conversation stays readable next to the thread. The sidebar makes room before the conversation does.
    static var conversationWidth: Double { 440 }
    /// Below this the sidebar hides while a thread is open.
    static var windowWidthWithSidebar: Double { NativeChatWindowLayout<EmptyView, EmptyView>.widths.lowerBound + pageWidth + Double(NativeChatMetrics.pageMargin) }
    private static var pageWidth: Double { conversationWidth + 1 + widths.lowerBound }

    static func maximumSidebar(window: Double) -> Double { max(0, window - pageWidth - Double(NativeChatMetrics.pageMargin)) }
    static func width(_ saved: Double) -> Double { saved.isFinite ? min(widths.upperBound, max(widths.lowerBound, saved)) : usualWidth }

    @ViewBuilder let thread: Thread
    @AppStorage("nativeDesktop.threadWidth") private var savedWidth = 400.0
    @State private var dragStart: Double?

    var body: some View {
        thread
            .overlay(alignment: .leading) { GeometryReader { shown in resizeHandle(shown.size.width) } }
            .frame(minWidth: Self.widths.lowerBound, maxWidth: Self.width(savedWidth), maxHeight: .infinity)
            .layoutPriority(1)
            .accessibilityElement(children: .contain).accessibilityLabel("Thread")
    }

    private func resizeHandle(_ width: Double) -> some View {
        Color.clear.frame(width: 6).frame(maxHeight: .infinity).contentShape(Rectangle()).offset(x: -4)
            .onHover { ($0 ? NSCursor.resizeLeftRight : .arrow).set() }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                if dragStart == nil { dragStart = width }
                savedWidth = Self.width((dragStart ?? width) - drag.translation.width)
            }.onEnded { _ in dragStart = nil })
            .accessibilityHidden(true)
    }
}
