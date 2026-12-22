import AppKit
import ImageIO
import SwiftUI

struct NativeViewerImage {
    let image:NSImage
    let frameCount:Int
    private(set) var isFallbackPreview = false
    static let maximumPixels = 64_000_000
    static let maximumResidentFrames = 240
    static let maximumBytes = 32 * 1024 * 1024

    /// Keep a bounded first frame when the full image or animation exceeds the display budget.
    static func decodeForDisplay(_ data: Data, original: Bool) -> Self? {
        guard data.count <= maximumBytes else { return nil }
        return decode(data,original:original) ?? NativeImagePreview.decode(data,maximumPixelSize:4096).map {
            Self(image:$0,frameCount:1,isFallbackPreview:true)
        }
    }

    // Decode off the main actor. Callers recheck ownership before publishing the image.
    static func load(_ data: Data, original: Bool) async throws -> Self? {
        try Task.checkCancellation()
        let display = decodeForDisplay(data,original:original)
        try Task.checkCancellation()
        return display
    }
    /// The explicit viewer has a larger animation and resolution budget than inline thumbnails.
    static func decode(_ data:Data,original:Bool)->Self? {
        guard data.count <= maximumBytes,let source = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],let w = properties[kCGImagePropertyPixelWidth] as? Int,let h = properties[kCGImagePropertyPixelHeight] as? Int,w > 0,h > 0,w <= 32768,h <= 32768 else {return nil}
        if NativeAnimatedImage.isAnimation(source) {
            return NativeAnimatedImage.decode(data,source:source,maximumResidentFrames:maximumResidentFrames,
                maximumPixels:maximumPixels).map {
                Self(image:$0,frameCount:CGImageSourceGetCount(source))
            }
        }
        if !original {return NativeImagePreview.decode(data,maximumPixelSize:4096).map {.init(image:$0,frameCount:1)}}
        guard Int64(w)*Int64(h) <= maximumPixels,let cg = CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:max(w,h),kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else {return nil}
        return .init(image:NSImage(cgImage:cg,size:NSSize(width:cg.width,height:cg.height)),frameCount:1)
    }
}

struct NativeImageRasterView:NSViewRepresentable {
    let image:NSImage
    let playing:Bool
    let label:String
    var keepVisibleCenter = false
    var didFinishPlayback: (() -> Void)? = nil
    func makeNSView(context:Context)->NativePlaybackImageView {let view = NativePlaybackImageView();view.imageScaling = .scaleProportionallyUpOrDown;view.animates = false;return view}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativePlaybackImageView, context: Context) -> CGSize? {
        NativeInlineImageLayout.fit(image.size,proposal:proposal)
    }
    func updateNSView(_ view:NativePlaybackImageView,context:Context) {
        if keepVisibleCenter, let previous = view.image, previous !== image,
           let scroll = view.enclosingScrollView, view.bounds.width > 0, view.bounds.height > 0 {
            let clip = scroll.contentView
            let middle = view.convert(CGPoint(x:clip.bounds.midX, y:clip.bounds.midY), from:clip)
            let center = CGPoint(x:middle.x / view.bounds.width, y:middle.y / view.bounds.height)
            // The higher-resolution raster gets its new frame in the next layout.
            DispatchQueue.main.async { [weak view, weak scroll, weak image] in
                guard let view, let scroll, let image, view.image === image,
                      view.window != nil, view.enclosingScrollView === scroll else { return }
                scroll.window?.contentView?.layoutSubtreeIfNeeded()
                let clip = scroll.contentView
                let point = view.convert(CGPoint(x:center.x * view.bounds.width, y:center.y * view.bounds.height), to:clip)
                var visible = clip.bounds
                visible.origin = CGPoint(x:point.x - visible.width / 2, y:point.y - visible.height / 2)
                clip.scroll(to:clip.constrainBoundsRect(visible).origin)
                scroll.reflectScrolledClipView(clip)
            }
        }
        view.didFinishPlayback = didFinishPlayback
        view.display(image,playing:playing)
        view.setAccessibilityLabel(label)
    }
    static func dismantleNSView(_ view:NativePlaybackImageView,coordinator:()) {
        view.didFinishPlayback = nil
        view.display(nil,playing:false)
    }
}
