import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum NativeScreenshotCrop {
    struct Target: Identifiable {
        let id: UUID
        let file: URL
    }

    struct Preview {
        let image: CGImage
        let pixels: CGSize
    }

    private static func source(_ file: URL) throws -> CGImageSource {
        let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize,
              size <= NativeComposerAttachmentReader.maximumImageBytes,
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.png.identifier else { throw invalidImage }
        return source
    }

    private static var invalidImage: ChatTransferError {
        ChatTransferError(interfaceKey: "Could not crop this screenshot. Try retaking it.")
    }

    private static func pixels(_ source: CGImageSource) throws -> CGSize {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...16000).contains(width), (1...16000).contains(height), width <= 32_000_000 / height else { throw invalidImage }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    private static func decode(_ source: CGImageSource, limit: Int) throws -> CGImage {
        try Task.checkCancellation()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit, kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { throw invalidImage }
        return image
    }

    static func preview(_ file: URL) async throws -> Preview {
        let source = try source(file)
        let size = try pixels(source)
        return try Preview(image: decode(source, limit: 1024), pixels: size)
    }

    // Input and output rectangles both start at the top left. The gesture's view fits the image exactly.
    static func selection(from start: CGPoint, to end: CGPoint, in view: CGSize, pixels: CGSize) -> CGRect? {
        guard view.width > 0, view.height > 0 else { return nil }
        let x = { (point: CGPoint) in min(max(0, point.x / view.width), 1) * pixels.width }
        let y = { (point: CGPoint) in min(max(0, point.y / view.height), 1) * pixels.height }
        let rect = CGRect(x: min(x(start), x(end)), y: min(y(start), y(end)),
                          width: abs(x(end) - x(start)), height: abs(y(end) - y(start)))
        return rect.isEmpty ? nil : rect.integral
    }

    static func render(_ file: URL, rect: CGRect) async throws -> Data {
        let source = try source(file)
        let size = try pixels(source)
        guard rect.width > 0, rect.height > 0, rect == rect.integral,
              CGRect(origin: .zero, size: size).contains(rect) else { throw invalidImage }
        let image = try decode(source, limit: Int(max(size.width, size.height)))
        guard image.width == Int(size.width), image.height == Int(size.height),
              let crop = image.cropping(to: rect) else { throw invalidImage }
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw invalidImage }
        CGImageDestinationAddImage(output, crop, nil)
        guard CGImageDestinationFinalize(output) else { throw invalidImage }
        return data as Data
    }
}

struct NativeScreenshotCropView: View {
    let file: URL
    let apply: (CGRect) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var preview: NativeScreenshotCrop.Preview?
    @State private var failed = false
    @State private var left = ""
    @State private var top = ""
    @State private var width = ""
    @State private var height = ""

    private var rect: CGRect? {
        guard let size = preview?.pixels, let x = Int(left), let y = Int(top),
              let w = Int(width), let h = Int(height), x >= 0, y >= 0, w > 0, h > 0,
              w <= Int(size.width), h <= Int(size.height), x <= Int(size.width) - w, y <= Int(size.height) - h else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func select(_ rect: CGRect) {
        left = String(Int(rect.minX))
        top = String(Int(rect.minY))
        width = String(Int(rect.width))
        height = String(Int(rect.height))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Crop screenshot").nativeDialogTitle()
            if let preview {
                Text("Drag across the image or enter the crop area in pixels.").font(.nativeInterface)
                GeometryReader { container in
                    let scale = min(container.size.width / preview.pixels.width, container.size.height / preview.pixels.height)
                    let size = CGSize(width: preview.pixels.width * scale, height: preview.pixels.height * scale)
                    Image(decorative: preview.image, scale: 1).resizable()
                        .frame(width: size.width, height: size.height)
                        .overlay(alignment: .topLeading) {
                            if let rect {
                                Rectangle().strokeBorder(.white, lineWidth: 2)
                                    .background(NativeChatColors.accent.opacity(0.12))
                                    .shadow(color: .black, radius: 1)
                                    .frame(width: rect.width * scale, height: rect.height * scale)
                                    .offset(x: rect.minX * scale, y: rect.minY * scale)
                            }
                        }
                        .overlay {
                            ScreenshotCropInput { start, end, bounds in
                                if let rect = NativeScreenshotCrop.selection(from: start, to: end, in: bounds, pixels: preview.pixels) {
                                    select(rect)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack {
                    field("Left", $left)
                    field("Top", $top)
                    field("Width", $width)
                    field("Height", $height)
                }
            } else if failed {
                Text("Could not crop this screenshot. Try retaking it.")
                Spacer()
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply crop") { if let rect { apply(rect); dismiss() } }
                    .buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(rect == nil || rect?.size == preview?.pixels)
            }
        }
        .padding(20).frame(width: 600, height: 450)
        .task(id: file) {
            do {
                let loaded = try await NativeScreenshotCrop.preview(file)
                try Task.checkCancellation()
                preview = loaded
                select(CGRect(origin: .zero, size: loaded.pixels))
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    private func field(_ label: LocalizedStringKey, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.nativeDetail)
            TextField(label, text: value)
        }
    }
}

private struct ScreenshotCropInput: NSViewRepresentable {
    let select: (CGPoint, CGPoint, CGSize) -> Void

    func makeNSView(context: Context) -> Canvas { Canvas() }
    func updateNSView(_ view: Canvas, context: Context) { view.select = select }

    final class Canvas: NSView {
        var select: ((CGPoint, CGPoint, CGSize) -> Void)?
        private var start: CGPoint?
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        override func mouseDown(with event: NSEvent) {
            start = convert(event.locationInWindow, from: nil)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            select?(start, convert(event.locationInWindow, from: nil), bounds.size)
        }

        override func mouseUp(with event: NSEvent) {
            mouseDragged(with: event)
            start = nil
        }
    }
}
