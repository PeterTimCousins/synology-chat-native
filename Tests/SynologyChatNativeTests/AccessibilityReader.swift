import AppKit

/// Reads what a test window shows to VoiceOver.
@MainActor enum AccessibilityReader {
    static func elements(in root: NSView) -> [AnyObject] {
        var pending: [AnyObject] = [root], seen = Set<ObjectIdentifier>(), found: [AnyObject] = []
        while let item = pending.popLast() {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            found.append(item); pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            guard let view = item as? NSView else { continue }
            pending += view.subviews
            if let scroll = view as? NSScrollView { pending += content(of: scroll, in: root) }
        }
        return found
    }
    /// SwiftUI lists the content of a scroll view only once something asks what is at a point inside it.
    private static func content(of scroll: NSScrollView, in root: NSView) -> [AnyObject] {
        guard let window = root.window, !scroll.isHiddenOrHasHiddenAncestor else { return [] }
        let area = scroll.convert(scroll.bounds, to: nil)
        var tops: [ObjectIdentifier: AnyObject] = [:]
        for y in stride(from: area.minY + 4, to: area.maxY, by: 8) {
            for part in [0.08, 0.3, 0.5, 0.92] {
                let point = window.convertPoint(toScreen: NSPoint(x: area.minX + area.width * part, y: y))
                guard var top = root.accessibilityHitTest(point) as AnyObject?, !(top is NSView) else { continue }
                while let parent = top.accessibilityParent?() as AnyObject?, !(parent is NSView), !(parent is NSWindow) { top = parent }
                tops[ObjectIdentifier(top)] = top
            }
        }
        return Array(tops.values)
    }
    static func names(_ item: AnyObject) -> [String] {
        ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { text(item, $0) }
    }
    /// Some elements answer with an attributed string, which cannot be read as a plain one.
    private static func text(_ item: AnyObject, _ key: String) -> String? {
        guard item.responds(to: Selector(key)) else { return nil }
        let value = (item as? NSObject)?.value(forKey: key)
        return (value as? NSAttributedString)?.string ?? value as? String
    }
}
