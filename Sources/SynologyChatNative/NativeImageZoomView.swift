import AppKit
import SwiftUI

/// Image geometry, gestures and keyboard zoom use the same physical-pixel scale in both galleries.
struct NativeImageZoomView<Placeholder: View, Status: View>: View {
    let currentImage: () -> NSImage?
    let label: String
    let playing: Bool
    let canvas: Color
    var sourceDimensions: ChatPreviewImageDimensions? = nil
    var didFinishPlayback: (() -> Void)? = nil
    var zoomOutLabel: LocalizedStringKey = "Zoom image out"
    var zoomInLabel: LocalizedStringKey = "Zoom image in"
    var previousImage: (() -> Void)? = nil
    var nextImage: (() -> Void)? = nil
    var dismissGallery: (() -> Void)? = nil
    var galleryDetail: Text? = nil
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let status: () -> Status

    @State private var mode = NativeImageViewerZoom.Mode.fit
    private var zoom: NativeImageViewerZoom {
        get { NativeImageViewerZoom(mode: mode, sourceSize: sourceDimensions.map { CGSize(width: $0.width, height: $0.height) }) }
        nonmutating set { mode = newValue.mode }
    }
    @State private var viewport = CGSize.zero
    @State private var visible = false
    @State private var hoverEdge: HorizontalEdge?
    @GestureState private var magnification: CGFloat = 1
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let image = currentImage()
        VStack(spacing: 0) {
            if dismissGallery != nil {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: label).font(.nativeHeading).truncationMode(.middle)
                        galleryDetail?.font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    zoomControls(imageSize: image?.size ?? .zero).disabled(image == nil)
                    Divider().frame(height: 18)
                    status()
                }
                .buttonStyle(NativeToolbarButtonStyle()).padding(.horizontal, 16).padding(.vertical, 10)
            }
            GeometryReader { geometry in
                ZStack {
                    canvas
                    if let image {
                        imageCanvas(image, viewportSize: geometry.size)
                    } else {
                        if let dismissGallery {
                            NativeGalleryClicks(immediate: true, previous: previousImage, next: nextImage) { _, _ in dismissGallery() }
                        } else if previousImage != nil || nextImage != nil {
                            NativeGalleryClicks { point, double in
                                guard visible, currentImage() == nil, !double else { return }
                                navigate(at: point.x, width: geometry.size.width)
                            }
                        }
                        placeholder()
                    }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location): hoverEdge = location.x < geometry.size.width / 4 ? .leading : .trailing
                    case .ended: hoverEdge = nil
                    }
                }
                .overlay {
                    if dismissGallery != nil {
                        HStack {
                            if let previousImage {
                                navigationButton(.leading, action: previousImage)
                            }
                            Spacer()
                            if let nextImage {
                                navigationButton(.trailing, action: nextImage)
                            }
                        }.padding(.horizontal, NativeGalleryClicks.edgeInset)
                    } else if zoom.isFit, let edge = hoverEdge, edge == .leading ? previousImage != nil : nextImage != nil {
                        Image(systemName: edge == .leading ? "chevron.left" : "chevron.right")
                            .foregroundColor(.white).padding(10).background(.black.opacity(0.65), in: Circle())
                            .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: edge == .leading ? .leading : .trailing)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .onAppear { viewport = geometry.size }
                .onChange(of:geometry.size) { viewport = $0 }
            }
            if dismissGallery == nil {
                Divider().overlay(NativeChatColors.separator)
                HStack(spacing: 10) {
                    zoomControls(imageSize: image?.size ?? .zero)
                    Spacer(minLength: 8)
                    status()
                }.buttonStyle(NativeToolbarButtonStyle()).padding(.horizontal, 16).padding(.vertical, 8)
                    .disabled(image == nil)
            }
        }
        .background(NativeImageViewerKeysView(enabled: visible && image != nil, action: handleKey, dismissGallery: visible ? dismissGallery : nil))
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }

    private func navigationButton(_ edge: HorizontalEdge, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: edge == .leading ? "chevron.left" : "chevron.right")
                .font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
                .frame(width: NativeGalleryClicks.diameter, height: NativeGalleryClicks.diameter).background(.black.opacity(0.65), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(edge == .leading ? "Previous image" : "Next image")
        .keyboardShortcut(edge == .leading ? .leftArrow : .rightArrow, modifiers: [])
        .opacity(hoverEdge != nil ? 1 : 0.35)
    }

    private var canvasHelp: LocalizedStringKey {
        if dismissGallery == nil && zoom.isFit && (previousImage != nil || nextImage != nil) {
            return "Click the left quarter for the previous image or the rest for the next image. Double-click the image for actual size. Pinch to zoom."
        }
        return "Pinch to zoom. Double-click the image to switch between Fit and 100%."
    }

    private func navigate(at x: CGFloat, width: CGFloat) {
        if x < width / 4 { previousImage?() } else { nextImage?() }
    }

    private func imageCanvas(_ image: NSImage, viewportSize: CGSize) -> some View {
        let effective = zoom.magnified(magnification,imageSize:image.size,viewport:viewportSize,displayScale:displayScale)
        let size = effective.layoutSize(imageSize:image.size,viewport:viewportSize,displayScale:displayScale)
        let imageFrame = CGRect(x: max(0, (viewportSize.width - size.width) / 2),
                                y: max(0, (viewportSize.height - size.height) / 2),
                                width: size.width, height: size.height)
        return ScrollView([.horizontal, .vertical]) {
            NativeImageRasterView(image:image,playing:playing,label:label,keepVisibleCenter:!zoom.isFit,didFinishPlayback:didFinishPlayback)
                .frame(width:size.width,height:size.height)
                .frame(minWidth:viewportSize.width,minHeight:viewportSize.height)
                .overlay {
                    NativeGalleryClicks(immediate: dismissGallery != nil,
                                        previous: dismissGallery == nil ? nil : previousImage,
                                        next: dismissGallery == nil ? nil : nextImage) { point, double in
                        guard visible, currentImage() === image else { return }
                        if double {
                            if imageFrame.contains(point) { zoom.toggleActualSize() }
                        } else if let dismissGallery {
                            if !imageFrame.contains(point) { dismissGallery() }
                        } else if zoom.isFit {
                            navigate(at: point.x, width: viewportSize.width)
                        }
                    }
                }
                .help(canvasHelp)
                .accessibilityLabel(label)
        }
        .simultaneousGesture(MagnificationGesture()
            .updating($magnification) { value,state,_ in state = value }
            .onEnded { value in
                guard visible, NSApp.isActive, currentImage() === image else { return }
                zoom = zoom.magnified(value,imageSize:image.size,viewport:viewportSize,displayScale:displayScale)
            })
    }

    private func handleKey(_ action: NativeViewerZoomKeys.Action) {
        guard let image = currentImage() else { return }
        switch action {
        case .zoomIn: zoom.step(1,imageSize:image.size,viewport:viewport,displayScale:displayScale)
        case .zoomOut: zoom.step(-1,imageSize:image.size,viewport:viewport,displayScale:displayScale)
        case .fit: zoom.fit()
        case .actualSize: zoom.actualSize()
        }
    }

    private func zoomControls(imageSize: CGSize) -> some View {
        let effective = zoom.magnified(magnification,imageSize:imageSize,viewport:viewport,displayScale:displayScale)
        let fraction = effective.fraction(imageSize:imageSize,viewport:viewport,displayScale:displayScale)
        let percent = Int((fraction * 100).rounded())
        return HStack(spacing: dismissGallery == nil ? 10 : 5) {
            Button { handleKey(.zoomOut) } label: { Image(systemName:"minus.magnifyingglass") }
                .accessibilityLabel(zoomOutLabel).help("Zoom image out (Control–Command–Minus)")
                .disabled(zoom.next(-1,imageSize:imageSize,viewport:viewport,displayScale:displayScale) == nil)
            Text(fraction < 0.01 ? "<1%" : "\(percent)%")
                .font(.system(size:12,weight:.medium,design:.monospaced)).frame(minWidth:46)
                .accessibilityLabel("Image zoom \(percent) percent")
                .opacity(imageSize == .zero ? 0 : 1)
                .accessibilityHidden(imageSize == .zero)
            Button { handleKey(.zoomIn) } label: { Image(systemName:"plus.magnifyingglass") }
                .accessibilityLabel(zoomInLabel).help("Zoom image in (Control–Command–Plus or Equals)")
                .disabled(zoom.next(1,imageSize:imageSize,viewport:viewport,displayScale:displayScale) == nil)
            Divider().frame(height:18)
            Button("Fit") { handleKey(.fit) }.disabled(zoom.isFit)
                .help("Fit image to the window (Control–Command–0)")
            Button("100%") { handleKey(.actualSize) }.disabled(zoom.mode == .percentage(1))
                .accessibilityLabel("Actual image size").help("One image pixel per display pixel (Control–Command–1)")
        }.fixedSize()
    }
}

private struct NativeGalleryClicks: NSViewRepresentable {
    // Gallery singles act only on the backdrop or a navigation button, so
    // they needn't wait for a possible double-click on the image.
    static let diameter: CGFloat = 36
    static let edgeInset: CGFloat = 12
    var immediate = false
    var previous: (() -> Void)?
    var next: (() -> Void)?
    let clicked: (CGPoint, Bool) -> Void

    func makeNSView(context: Context) -> Surface { Surface(immediate: immediate) }
    func updateNSView(_ view: Surface, context: Context) { view.parent = self }

    final class Surface: NSView, NSGestureRecognizerDelegate {
        var parent: NativeGalleryClicks?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        init(immediate: Bool) {
            super.init(frame: .zero)
            setAccessibilityElement(false)
            let single = NSClickGestureRecognizer(target: self, action: #selector(didClick(_:)))
            let double = NSClickGestureRecognizer(target: self, action: #selector(didClick(_:)))
            double.numberOfClicksRequired = 2
            if !immediate { single.delegate = self }
            addGestureRecognizer(single)
            addGestureRecognizer(double)
        }
        required init?(coder: NSCoder) { nil }

        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRequireFailureOf other: NSGestureRecognizer) -> Bool {
            other.view === self && (other as? NSClickGestureRecognizer)?.numberOfClicksRequired == 2
        }

        @objc private func didClick(_ gesture: NSClickGestureRecognizer) {
            guard let parent else { return }
            let point = gesture.location(in: self)
            // AppKit can receive the click underneath a SwiftUI overlay button.
            // The arrows stay fixed to the viewport even when zoomed and scrolled.
            let viewport = bounds.intersection(visibleRect)
            let radius = diameter / 2
            func hitsArrow(at x: CGFloat) -> Bool {
                hypot(point.x - x, point.y - viewport.midY) <= radius
            }
            if let previous = parent.previous, hitsArrow(at: viewport.minX + edgeInset + radius) {
                previous()
            } else if let next = parent.next, hitsArrow(at: viewport.maxX - edgeInset - radius) {
                next()
            } else {
                parent.clicked(point, gesture.numberOfClicksRequired == 2)
            }
        }
    }
}
