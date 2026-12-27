import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Lets a file of a message be dragged to Finder or another app. It is read from the server once it has been dropped.
struct NativeFileDragSource: NSViewRepresentable {
    let post: ChatPost
    let model: NativeChatPreviewModel
    var help: String? = nil
    /// A click that does not become a drag.
    var open: (() -> Void)? = nil

    func makeNSView(context: Context) -> Source { let view = Source(); view.setAccessibilityElement(false); return view }
    func updateNSView(_ view: Source, context: Context) {
        view.file = { [weak model] in model.flatMap { NativeFilePromise(post: post, model: $0) } }
        view.open = open; view.toolTip = help
    }

    final class Source: NSView, NSDraggingSource {
        var file: (() -> NativeFilePromise?)?
        var open: (() -> Void)?
        private var pressed: NSPoint?

        override func mouseDown(with event: NSEvent) {
            // A click with Control asks for the message menu, which belongs to the view behind this one.
            guard !event.modifierFlags.contains(.control) else { pressed = nil; super.mouseDown(with: event); return }
            pressed = event.locationInWindow
        }
        override func mouseUp(with event: NSEvent) {
            guard pressed != nil else { return }
            pressed = nil
            if bounds.contains(convert(event.locationInWindow, from: nil)) { open?() }
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start = pressed, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
            pressed = nil
            guard let file = file?() else { return }
            let item = NSDraggingItem(pasteboardWriter: file)
            // Only the part that is not scrolled away.
            let shown = visibleRect.intersection(bounds)
            item.setDraggingFrame(shown, contents: picture(shown))
            beginDraggingSession(with: [item], event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
        private func picture(_ shown: NSRect) -> NSImage? {
            guard let content = window?.contentView else { return nil }
            let area = convert(shown, to: content)
            guard let copy = content.bitmapImageRepForCachingDisplay(in: area) else { return nil }
            content.cacheDisplay(in: area, to: copy)
            let image = NSImage(size: area.size); image.addRepresentation(copy)
            return image
        }
    }
}

final class NativeFilePromise: NSFilePromiseProvider {
    private var writer: Writer?

    @MainActor convenience init?(post: ChatPost, model: NativeChatPreviewModel) {
        guard model.canSaveAttachment(post) else { return nil }
        let name = ChatMultipartBody.safeFilename(model.attachmentName(post))
        let writer = Writer(post: post, name: name, model: model)
        self.init(fileType: (UTType(filenameExtension: (name as NSString).pathExtension) ?? .data).identifier, delegate: writer)
        self.writer = writer
    }
    // The conversation it comes from does not offer to send it again.
    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [.init(NativeConversationFileDropReader.ownDragType)]
    }
    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type.rawValue == NativeConversationFileDropReader.ownDragType ? Data() : super.pasteboardPropertyList(forType: type)
    }

    private final class Writer: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
        private let post: ChatPost, name: String
        @MainActor private weak var model: NativeChatPreviewModel?
        @MainActor init(post: ChatPost, name: String, model: NativeChatPreviewModel) { self.post = post; self.name = name; self.model = model }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
            Task { @MainActor in
                do {
                    guard let model else { throw CancellationError() }
                    try await model.writeDraggedFile(post, to: url)
                    completionHandler(nil)
                } catch { completionHandler(error) }
            }
        }
    }
}
