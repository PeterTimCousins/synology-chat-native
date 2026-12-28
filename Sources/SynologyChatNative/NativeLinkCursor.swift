import AppKit
import SwiftUI

/// Use the rendered runs so a wrapped URL gets a hand on each line, without
/// taking clicks, selection or context menus away from the underlying Text.
struct NativeSelectableLinkText: View {
    let value: AttributedString

    @available(macOS 14, *)
    private struct LinkRun: TextAttribute {}

    var body: some View {
        if #available(macOS 14, *) {
            let text = value.runs[\.link].reduce(Text(verbatim: "")) { result, item in
                let (link, range) = item
                let part = Text(AttributedString(value[range]))
                return result + (link == nil ? part : part.customAttribute(LinkRun()))
            }
            text.textSelection(.enabled)
                .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                    GeometryReader { proxy in
                        NativeLinkCursor(rects: layouts.flatMap { anchored -> [CGRect] in
                            let origin = proxy[anchored.origin]
                            return anchored.layout.flatMap { line in
                                line.compactMap { run in
                                    guard run[LinkRun.self] != nil else { return nil }
                                    return run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                                }
                            }
                        })
                    }
                }
        } else {
            Text(value).textSelection(.enabled).overlay {
                if value.link != nil { NativeLinkCursor() }
            }
        }
    }
}

struct NativeLinkCursor: NSViewRepresentable {
    var rects: [CGRect]? = nil

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        guard view.rects != rects else { return }
        view.rects = rects
        view.window?.invalidateCursorRects(for: view)
    }

    final class Surface: NSView {
        var rects: [CGRect]?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func resetCursorRects() {
            for rect in rects ?? [bounds] {
                let visible = rect.intersection(visibleRect)
                if !visible.isEmpty { addCursorRect(visible, cursor: .pointingHand) }
            }
        }
    }
}
