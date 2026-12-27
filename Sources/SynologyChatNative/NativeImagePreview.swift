import AppKit
import ImageIO

enum NativeImagePreview {
    /// Decode a single bounded frame instead of expanding the full-resolution image.
    static func decode(_ data: Data, maximumPixelSize: Int = 640) -> NSImage? {
        guard maximumPixelSize > 0, maximumPixelSize <= 4096 else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let firstFrame = NativeAPNGPlayback.firstFrameSource(data, original: source),
              let image = CGImageSourceCreateThumbnailAtIndex(firstFrame, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
    /// For pictures of websites anybody can link to: away from the main thread, and nothing the picture viewer would refuse.
    static func load(_ data: Data, maximumPixelSize: Int = 640) async -> NSImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= NativeViewerImage.maximumPixels / height else { return nil }
        return decode(data, maximumPixelSize: maximumPixelSize)
    }
}
