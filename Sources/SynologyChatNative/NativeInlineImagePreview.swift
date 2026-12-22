import AppKit
import ImageIO
import SwiftUI

/// Inline animation has a smaller budget than the explicit original-image viewer.
/// Oversized animations still get a bounded static thumbnail and remain openable.
enum NativeInlineImagePreview {
    static let maximumEncodedBytes = ChatAPIClient.ImagePreviewSize.medium.maximumBytes
    static let maximumResidentFrames = 60
    static let maximumDimension = 640
    static let maximumAnimationPixels = 4_000_000

    static func decode(_ data: Data) -> NSImage? {
        thumbnail(data)?.image
    }

    static func load(_ data: Data) async -> (image:NSImage, cost:Int)? {
        guard !Task.isCancelled else { return nil }
        return thumbnail(data)
    }

    private static func thumbnail(_ data: Data) -> (image:NSImage, cost:Int)? {
        if data.count <= maximumEncodedBytes,
           let source = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
           NativeAnimatedImage.isAnimation(source),
           let animation = NativeAnimatedImage.decode(data,source:source,maximumResidentFrames:maximumResidentFrames,
                maximumPixels:maximumAnimationPixels,thumbnailDimension:maximumDimension) {
            return (animation,memoryCost(animation,encodedBytes:data.count))
        }
        guard !Task.isCancelled, let still = NativeImagePreview.decode(data) else { return nil }
        return (still,memoryCost(still,encodedBytes:0))
    }

    static func frameCount(_ image: NSImage) -> Int {
        if let sequence = image.playbackFrames { return sequence.frameCount }
        return max(1,image.representations.compactMap { $0 as? NSBitmapImageRep }.first?.value(forProperty:.frameCount) as? Int ?? 1)
    }

    static func memoryCost(_ image: NSImage, encodedBytes: Int) -> Int {
        if let sequence = image.playbackFrames { return sequence.playbackRasterBytes + max(0,encodedBytes) }
        let frames = frameCount(image)
        return Int(image.size.width * image.size.height * 4) * frames + (frames > 1 ? max(0,encodedBytes) : 0)
    }
}

/// The containing SwiftUI button owns clicks; this image must not swallow them.
final class NativeInlineImageRaster: NativePlaybackImageView {
    private weak var observedClip: NSClipView?
    private var viewportObservers: [NSObjectProtocol] = []
    private var playbackRequested = false
    private var playingWhileVisible = false
    private var finished = false

    func setThumbnail(_ thumbnail: NSImage?, playing: Bool) {
        if image !== thumbnail {
            finished = false
            didFinishPlayback = { [weak self] in self?.finished = true }
        }
        playbackRequested = playing
        observeViewport()
        updatePlayback(thumbnail)
    }

    private var shouldPlay: Bool {
        playbackRequested && !finished && window != nil && !isHiddenOrHasHiddenAncestor && bounds.intersects(visibleRect)
    }

    private func observeViewport() {
        let clip = playbackRequested && window != nil ? enclosingScrollView?.contentView : nil
        guard clip !== observedClip else { return }
        let center = NotificationCenter.default
        viewportObservers.forEach(center.removeObserver)
        viewportObservers.removeAll()
        observedClip = clip
        if let clip {
            var ancestor: NSView? = clip
            while let view = ancestor {
                if let viewport = view as? NSClipView {
                    viewport.postsBoundsChangedNotifications = true
                    viewportObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: viewport, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.viewportChanged() }
                    })
                }
                ancestor = view.superview
            }
        }
    }

    private func updatePlayback(_ thumbnail: NSImage?) {
        let playing = shouldPlay
        guard thumbnail !== image || playing != playingWhileVisible else { return }
        playingWhileVisible = playing
        display(thumbnail, playing: playing)
    }

    private func viewportChanged() {
        if playbackRequested { updatePlayback(image) }
    }

    deinit { viewportObservers.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeViewport()
        viewportChanged()
    }

    override func layout() {
        super.layout()
        observeViewport()
        viewportChanged()
    }

    override func viewDidHide() { super.viewDidHide(); viewportChanged() }
    override func viewDidUnhide() { super.viewDidUnhide(); viewportChanged() }

    // NSImageView's image-sized intrinsic minimum otherwise overflows small tiles.
    override var intrinsicContentSize: NSSize { .zero }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

enum NativeInlineImageLayout {
    static func fit(_ imageSize: CGSize, proposal: ProposedViewSize) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? imageSize.width
        let height = proposal.height.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? imageSize.height
        let scale = min(width / max(1,imageSize.width),height / max(1,imageSize.height))
        return CGSize(width:imageSize.width * scale,height:imageSize.height * scale)
    }
}

private struct NativeInlineRasterHost: NSViewRepresentable {
    let image: NSImage
    let playing: Bool
    let label: String
    func makeNSView(context: Context) -> NativeInlineImageRaster {
        let view = NativeInlineImageRaster()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = false
        return view
    }
    func updateNSView(_ view: NativeInlineImageRaster, context: Context) {
        view.setThumbnail(image,playing:playing)
        view.setAccessibilityLabel(label)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeInlineImageRaster, context: Context) -> CGSize? {
        NativeInlineImageLayout.fit(image.size,proposal:proposal)
    }
    static func dismantleNSView(_ view: NativeInlineImageRaster, coordinator: ()) {
        view.setThumbnail(nil,playing:false)
    }
}

/// Both the timeline and Files can keep a row mounted while its attachment changes.
struct NativePostThumbnail<Content: View>: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    @ViewBuilder let content: (NSImage?) -> Content
    @State private var loaded: (source: NativeChatPreviewModel.AttachmentIdentity, image: NSImage)?

    var body: some View {
        let request = model.thumbnailRequest(for: post)
        let source = request?.source
        let image = loaded.flatMap { $0.source == source ? $0.image : nil }
        content(image ?? model.cachedThumbnail(for: post))
            .task(id: request) {
                if let loaded, loaded.source == source { return }
                loaded = nil
                guard let source, let image = await model.thumbnail(for: post), !Task.isCancelled,
                      model.thumbnailRequest(for: post) == request else { return }
                loaded = (source, image)
            }
            .onDisappear { loaded = nil }
    }
}

struct NativeInlineImageView: View {
    let image: NSImage
    let label: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var applicationActive = false
    var body: some View {
        NativeInlineRasterHost(image:image,playing:visible && applicationActive && !reduceMotion && NativeInlineImagePreview.frameCount(image) > 1,label:label)
            .aspectRatio(image.size.width / max(1,image.size.height),contentMode:.fit)
            .allowsHitTesting(false)
            .onAppear { visible = true; applicationActive = NSApp.isActive && !NSApp.isHidden }
            .onDisappear { visible = false }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in applicationActive = !NSApp.isHidden }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didUnhideNotification)) { _ in applicationActive = NSApp.isActive }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in applicationActive = false }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didHideNotification)) { _ in applicationActive = false }
    }
}
