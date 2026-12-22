import AppKit
import SwiftUI

/// Loads the next page of a side list when somebody scrolls to its end. The button stays, for
/// short lists, for VoiceOver and for trying again.
struct NativeListEndObserver: NSViewRepresentable {
    static let distance: CGFloat = 200
    /// False while a page loads and after one failed, so that scrolling never repeats a failure.
    let canLoad: Bool
    let load: () -> Void

    func makeNSView(context: Context) -> Observer { let view = Observer(); view.configure(self); return view }
    func updateNSView(_ view: Observer, context: Context) { view.configure(self) }

    final class Observer: NSView {
        private var canLoad = false
        private var load: (() -> Void)?
        private weak var scroll: NSScrollView?
        private var tokens: [NSObjectProtocol] = []
        private var lastY: CGFloat?
        private var gesture = false
        private var gestureLoaded = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func configure(_ value: NativeListEndObserver) {
            canLoad = value.canLoad; load = value.load
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }

        private func attach() {
            guard scroll !== enclosingScrollView else { return }
            tokens.forEach(NotificationCenter.default.removeObserver); tokens = []
            scroll = enclosingScrollView
            lastY = scroll?.documentVisibleRect.minY; gesture = false; gestureLoaded = false
            guard let scroll else { return }
            func observe(_ name: Notification.Name, _ body: @escaping (Observer) -> Void) {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: scroll, queue: .main) { [weak self] _ in
                    if let self { body(self) }
                })
            }
            // Restoring a list's position also moves it, but sends none of these.
            observe(NSScrollView.willStartLiveScrollNotification) {
                $0.gesture = true; $0.gestureLoaded = false; $0.lastY = $0.scroll?.documentVisibleRect.minY
            }
            observe(NSScrollView.didLiveScrollNotification) { $0.scrolled() }
            observe(NSScrollView.didEndLiveScrollNotification) { $0.scrolled(); $0.gesture = false }
        }

        private func scrolled() {
            guard let scroll, let document = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect, before = lastY
            lastY = visible.minY
            guard let before, abs(visible.minY - before) > 0.5, (visible.minY > before) == document.isFlipped,
                  canLoad, !(gesture && gestureLoaded) else { return }
            let remaining = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            guard remaining <= NativeListEndObserver.distance else { return }
            gestureLoaded = gesture
            // The list says so itself once it has started, but not before the next update.
            canLoad = false
            load?()
        }
        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
}
