import AppKit
import SwiftUI
import XCTest

/// Renders a view offscreen; keeps the image only when NATIVE_EVIDENCE names a folder.
@MainActor func renderEvidence<V: View>(_ view: V, name: String, width: CGFloat, height: CGFloat) async throws -> NSBitmapImageRep {
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = host; window.orderBack(nil)
    defer { window.orderOut(nil); window.contentView = nil; window.close() }
    for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 15_000_000) }
    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
    if let folder = ProcessInfo.processInfo.environment["NATIVE_EVIDENCE"] {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
    return image
}
