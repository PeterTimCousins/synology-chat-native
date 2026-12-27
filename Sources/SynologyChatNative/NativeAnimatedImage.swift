import AppKit
import ImageIO
import ObjectiveC

/// An animation with independent, composited frames. An ordinary
/// NSImage consumer can draw the first frame without starting playback.
final class NativeFrameImage {
    struct Frame {
        let image: NSImage
        let duration: TimeInterval
    }
    /// In on-demand mode only the poster is permanently resident.
    let frames: [Frame]
    let frameCount: Int
    fileprivate let reader: NativeAnimationReader?
    let loopCount: Int
    let playbackRasterBytes: Int

    fileprivate init(frames: [Frame], loopCount: Int, rasterBytes: Int, frameCount: Int, reader: NativeAnimationReader?) {
        self.frameCount = frameCount
        self.reader = reader
        self.frames = frames
        self.loopCount = loopCount
        // The cache reserves space for the active raster and its prefetched successor.
        self.playbackRasterBytes = reader == nil ? rasterBytes : 3 * rasterBytes
    }
}

private final class PlaybackKey: Sendable {}

extension NSImage {
    private static let playbackKey = PlaybackKey()

    fileprivate(set) var playbackFrames: NativeFrameImage? {
        get { objc_getAssociatedObject(self,Unmanaged.passUnretained(Self.playbackKey).toOpaque()) as? NativeFrameImage }
        set { objc_setAssociatedObject(self,Unmanaged.passUnretained(Self.playbackKey).toOpaque(),newValue,.OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }
}

enum NativeAnimatedImage {
    static func isAnimation(_ source: CGImageSource) -> Bool {
        guard CGImageSourceGetCount(source) > 1 else { return false }
        switch CGImageSourceGetType(source) as String? {
        case "com.compuserve.gif", "public.png", "org.webmproject.webp": return true
        default: return false
        }
    }

    static func decode(_ data: Data, source: CGImageSource, maximumResidentFrames: Int,
                       maximumPixels: Int, thumbnailDimension: Int? = nil) -> NSImage? {
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        let keys: AnimationKeys
        let type = CGImageSourceGetType(source) as String?
        switch type {
        case "com.compuserve.gif":
            keys = (kCGImagePropertyGIFDictionary,kCGImagePropertyGIFLoopCount,kCGImagePropertyGIFDelayTime,kCGImagePropertyGIFUnclampedDelayTime)
        case "public.png":
            keys = (kCGImagePropertyPNGDictionary,kCGImagePropertyAPNGLoopCount,kCGImagePropertyAPNGDelayTime,kCGImagePropertyAPNGUnclampedDelayTime)
        case "org.webmproject.webp":
            keys = (kCGImagePropertyWebPDictionary,kCGImagePropertyWebPLoopCount,kCGImagePropertyWebPDelayTime,kCGImagePropertyWebPUnclampedDelayTime)
        default: return nil
        }
        let properties = CGImageSourceCopyProperties(source,nil) as? [CFString:Any]
        guard let info = properties?[keys.dictionary] as? [CFString:Any] else { return nil }
        // ImageIO reports total passes for a GIF, including its initial pass.
        let loops = info[keys.loops] as? Int ?? 1
        guard let first = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (info["CanvasPixelWidth" as CFString] ?? first[kCGImagePropertyPixelWidth]) as? Int,
              let height = (info["CanvasPixelHeight" as CFString] ?? first[kCGImagePropertyPixelHeight]) as? Int,
              (1...32768).contains(width), (1...32768).contains(height),
              width <= maximumPixels / height else { return nil }
        // ImageIO may composite at the source size before resizing a frame.
        // Check the source canvas above even when only a thumbnail is requested.
        let longestEdge = max(width, height)
        let outputEdge = min(thumbnailDimension ?? longestEdge, longestEdge)
        let downsample = outputEdge < longestEdge
        let stream = downsample || count > maximumResidentFrames || count > maximumPixels / (width * height)
        // Scaled rows read one frame at a time. Their decoded byte limit below
        // includes space for the displayed frame and its prefetched successor.
        guard downsample || !stream || width * height <= maximumPixels / 3 else { return nil }
        // AppKit plays continuous GIFs natively. Finite ones need the shared
        // frame player so that the gallery learns when to offer Replay.
        if !stream && type == "com.compuserve.gif" && loops == 0 {
            for index in 0..<count {
                guard !Task.isCancelled,
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                      let w = properties[kCGImagePropertyPixelWidth] as? Int, (1...width).contains(w),
                      let h = properties[kCGImagePropertyPixelHeight] as? Int, (1...height).contains(h) else { return nil }
            }
            guard let image = NSImage(data:data),
                  let bitmap = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
                  bitmap.value(forProperty:.frameCount) as? Int == count,
                  (1...width).contains(bitmap.pixelsWide), (1...height).contains(bitmap.pixelsHigh),
                  bitmap.pixelsWide * bitmap.pixelsHigh * count <= maximumPixels else { return nil }
            image.size = NSSize(width:bitmap.pixelsWide,height:bitmap.pixelsHigh)
            return image
        }

        var frameSource = source
        var firstFrame = 0
        if type == "public.png" {
            guard let playback = NativeAPNGPlayback.frameSource(data, original: source, count: count) else { return nil }
            (frameSource, firstFrame) = playback
        }
        let decoder = AnimationDecoder(source: frameSource, first: firstFrame, width: width, height: height,
                                       outputEdge: outputEdge, keys: keys, maximumFrameBytes: maximumPixels * 4 / (stream ? 3 : 1))
        var frames: [NativeFrameImage.Frame] = []
        var rasterBytes = 0
        for index in 0..<(stream ? 1 : count) {
            guard let decoded = decoder.frame(at: index) else { return nil }
            if stream { CGImageSourceRemoveCacheAtIndex(frameSource, firstFrame + index) }
            let frame = decoded.appKitFrame()
            if let first = frames.first, first.image.size != frame.image.size { return nil }
            rasterBytes += decoded.pixels.bytesPerRow * decoded.pixels.height
            guard rasterBytes <= maximumPixels * 4 else { return nil }
            frames.append(frame)
        }
        // Other NSImage consumers draw the poster normally. Its metadata owns
        // a separate first-frame image, so there is no ownership cycle.
        let firstImage = frames[0].image
        let poster = NSImage(size:firstImage.size)
        for rep in firstImage.representations { poster.addRepresentation(rep) }
        poster.playbackFrames = .init(frames:frames,loopCount:loops,rasterBytes:rasterBytes,
                                     frameCount:count,reader:stream ? NativeAnimationReader(decoder) : nil)
        return poster
    }
}

private typealias AnimationKeys = (dictionary: CFString, loops: CFString, delay: CFString, rawDelay: CFString)

private struct DecodedAnimationFrame {
    let pixels: CGImage
    let duration: TimeInterval

    func appKitFrame() -> NativeFrameImage.Frame {
        let size = NSSize(width: pixels.width, height: pixels.height)
        return .init(image: NSImage(cgImage: pixels, size: size), duration: duration)
    }
}

private struct AnimationDecoder {
    let source: CGImageSource
    let first, width, height, outputEdge: Int
    let keys: AnimationKeys
    let maximumFrameBytes: Int

    func frame(at offset: Int) -> DecodedAnimationFrame? {
        let index = first + offset
        guard !Task.isCancelled,
              let properties = CGImageSourceCopyPropertiesAtIndex(source,index,nil) as? [CFString:Any] else { return nil }
        guard let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...width).contains(w), (1...height).contains(h) else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let decoded: CGImage?
        if outputEdge < max(width, height) || (2...8).contains(orientation) {
            // ImageIO's full-size frame API returns storage-order pixels.
            // The thumbnail transform applies the orientation and requested scale together.
            decoded = CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: outputEdge,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        } else {
            decoded = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        let swapsAxes = (5...8).contains(orientation)
        let scale = Double(outputEdge) / Double(max(width, height))
        // ImageIO rounds the shorter dimension to a whole pixel.
        guard let cg = decoded, max(cg.width, cg.height) == outputEdge,
              abs(Double(cg.width) - Double(swapsAxes ? height : width) * scale) < 1,
              abs(Double(cg.height) - Double(swapsAxes ? width : height) * scale) < 1 else { return nil }
        guard cg.bytesPerRow <= maximumFrameBytes / cg.height else { return nil }
        let frameInfo = properties[keys.dictionary] as? [CFString:Any]
        let delay: Double
        if keys.dictionary == kCGImagePropertyGIFDictionary {
            delay = frameInfo?[keys.delay] as? Double ?? 0.1
        } else {
            guard let value = (frameInfo?[keys.rawDelay] ?? frameInfo?[keys.delay]) as? Double else { return nil }
            delay = value
        }
        guard delay.isFinite else { return nil }
        return .init(pixels: cg, duration: delay <= 0.010 ? 0.100 : delay)
    }
}

/// A gallery and a detached window can read the same file at different positions.
private actor NativeAnimationReader {
    let decoder: AnimationDecoder
    init(_ decoder: AnimationDecoder) { self.decoder = decoder }

    func frame(at offset: Int) -> DecodedAnimationFrame? {
        defer { CGImageSourceRemoveCacheAtIndex(decoder.source, decoder.first + offset) }
        return decoder.frame(at: offset)
    }
}

/// The playback cursor belongs to the view, so a gallery and thumbnail sharing
/// an image can pause, resume or disappear independently.
class NativePlaybackImageView: NSImageView {
    /// An image view signs up for dropped pictures and then refuses them, which would keep
    /// every file dropped on a picture from reaching the conversation behind it.
    override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {}
    var didFinishPlayback: (() -> Void)?
    private var frameIndex = 0
    private var completedLoops = 0
    private var wantsPlayback = false
    private var timer: Timer?
    private var deadline: TimeInterval = 0
    private var remaining: TimeInterval?

    private var currentFrame: NativeFrameImage.Frame?
    private var nextFrame: NativeFrameImage.Frame?
    private var pendingRead: Task<Void, Never>?
    private var waitingAtDeadline = false

    func display(_ next: NSImage?, playing: Bool) {
        if image !== next {
            stopTimer()
            animates = false
            currentFrame = next?.playbackFrames?.frames.first
            frameIndex = 0
            image = next
            completedLoops = 0
            remaining = nil
            wantsPlayback = false
        }
        guard let sequence = image?.playbackFrames else {
            animates = playing
            return
        }
        if playing != wantsPlayback {
            wantsPlayback = playing
            if !playing { stopTimer() }
            else if sequence.loopCount > 0 && completedLoops >= sequence.loopCount {
                frameIndex = 0
                currentFrame = sequence.frames.first
                completedLoops = 0
                needsDisplay = true
            }
        }
        scheduleFrame(in:sequence)
    }

    private func stopTimer() {
        pendingRead?.cancel()
        pendingRead = nil
        nextFrame = nil
        if waitingAtDeadline { remaining = 0 }
        waitingAtDeadline = false
        if let timer {
            remaining = max(0,deadline - ProcessInfo.processInfo.systemUptime)
            timer.invalidate()
            self.timer = nil
        }
    }

    private func scheduleFrame(in sequence: NativeFrameImage) {
        guard let currentFrame, wantsPlayback, window != nil, timer == nil,
              !waitingAtDeadline, sequence.loopCount == 0 || completedLoops < sequence.loopCount else { return }
        if let reader = sequence.reader, frameIndex + 1 < sequence.frameCount {
            let target = frameIndex + 1
            pendingRead = Task { [weak self] in
                let pixels = await reader.frame(at: target)
                guard !Task.isCancelled, let self else { return }
                self.pendingRead = nil
                guard let pixels, let poster = self.image,
                      pixels.pixels.width == Int(poster.size.width), pixels.pixels.height == Int(poster.size.height) else {
                    self.stopTimer()
                    self.wantsPlayback = false
                    self.didFinishPlayback?()
                    return
                }
                self.nextFrame = pixels.appKitFrame()
                if self.waitingAtDeadline { self.advance() }
            }
        }
        let delay = remaining ?? max(1.0 / 120,currentFrame.duration)
        deadline = ProcessInfo.processInfo.systemUptime + delay
        remaining = nil
        let next = Timer(timeInterval:delay,repeats:false) { [weak self] _ in
            MainActor.assumeIsolated { self?.advance() }
        }
        timer = next
        RunLoop.main.add(next,forMode:.common)
    }

    private func advance() {
        timer = nil
        guard wantsPlayback, let sequence = image?.playbackFrames else { return }
        if pendingRead != nil {
            waitingAtDeadline = true
            return
        }
        waitingAtDeadline = false
        if frameIndex + 1 == sequence.frameCount {
            completedLoops += 1
            if sequence.loopCount > 0 && completedLoops >= sequence.loopCount {
                didFinishPlayback?()
                return
            }
            currentFrame = sequence.frames.first
            frameIndex = 0
        } else {
            frameIndex += 1
            currentFrame = sequence.reader == nil ? sequence.frames[frameIndex] : nextFrame
            nextFrame = nil
        }
        needsDisplay = true
        scheduleFrame(in:sequence)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopTimer() }
        else if let sequence = image?.playbackFrames { scheduleFrame(in:sequence) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let frame = currentFrame?.image else { super.draw(dirtyRect); return }
        let scale = min(bounds.width / frame.size.width,bounds.height / frame.size.height)
        let width = frame.size.width * scale, height = frame.size.height * scale
        let rect = NSRect(x:bounds.midX-width/2,y:bounds.midY-height/2,width:width,height:height)
        frame.draw(in:rect,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:nil)
    }
}
