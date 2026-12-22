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
            GeometryReader { geometry in
                ZStack {
                    canvas
                    if let image {
                        imageCanvas(image, viewportSize: geometry.size)
                    } else {
                        if previousImage != nil || nextImage != nil {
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
                    if zoom.isFit, let edge = hoverEdge, edge == .leading ? previousImage != nil : nextImage != nil {
                        Image(systemName: edge == .leading ? "chevron.left" : "chevron.right")
                            .foregroundColor(.white).padding(10).background(.black.opacity(0.65), in: Circle())
                            .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: edge == .leading ? .leading : .trailing)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .onAppear { viewport = geometry.size }
                .onChange(of:geometry.size) { viewport = $0 }
            }
            Divider().overlay(NativeChatColors.separator)
            toolbar(imageSize: image?.size ?? .zero)
                .disabled(image == nil)
        }
        .background(NativeImageViewerKeysView(enabled: visible && image != nil, action: handleKey))
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }

    private var canvasHelp: LocalizedStringKey {
        if zoom.isFit && (previousImage != nil || nextImage != nil) {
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
                    NativeGalleryClicks { point, double in
                        guard visible, currentImage() === image else { return }
                        if double {
                            if imageFrame.contains(point) { zoom.toggleActualSize() }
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

    private func toolbar(imageSize: CGSize) -> some View {
        let effective = zoom.magnified(magnification,imageSize:imageSize,viewport:viewport,displayScale:displayScale)
        let fraction = effective.fraction(imageSize:imageSize,viewport:viewport,displayScale:displayScale)
        let percent = Int((fraction * 100).rounded())
        return HStack(spacing:10) {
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
            Spacer(minLength:8)
            status()
        }.buttonStyle(NativeToolbarButtonStyle()).padding(.horizontal,16).padding(.vertical,8)
    }
}

private struct NativeGalleryClicks: NSViewRepresentable {
    let clicked: (CGPoint, Bool) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.clicked = clicked }

    final class Surface: NSView, NSGestureRecognizerDelegate {
        var clicked: ((CGPoint, Bool) -> Void)?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(false)
            let single = NSClickGestureRecognizer(target: self, action: #selector(didClick(_:)))
            let double = NSClickGestureRecognizer(target: self, action: #selector(didClick(_:)))
            double.numberOfClicksRequired = 2
            single.delegate = self
            addGestureRecognizer(single)
            addGestureRecognizer(double)
        }
        required init?(coder: NSCoder) { nil }

        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRequireFailureOf other: NSGestureRecognizer) -> Bool {
            other.view === self && (other as? NSClickGestureRecognizer)?.numberOfClicksRequired == 2
        }

        @objc private func didClick(_ gesture: NSClickGestureRecognizer) {
            clicked?(gesture.location(in: self), gesture.numberOfClicksRequired == 2)
        }
    }
}
