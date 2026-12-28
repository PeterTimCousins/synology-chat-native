import AppKit
import SwiftUI

struct NativeImageViewer: View {
    @ObservedObject var model: NativeChatPreviewModel
    var didJumpToSource: (() -> Void)? = nil
    var sourceContextLabel:String = "Search result"
    @State private var paused = false
    @State private var applicationActive = NSApp.isActive
    @Environment(\.nativeChatStyle) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var detail: Text? {
        let position = model.imageViewerPosition ?? 0
        let count = model.imageViewerCount > 1 ? "\(position) / \(model.imageViewerCount)" : nil
        if model.searchImageOwner != nil, let post = model.imageViewerPost,
           let channel = model.channels.first(where: { $0.id == post.channel_id }) {
            return Text(verbatim: [count, sourceContextLabel, model.title(channel)].compactMap { $0 }.joined(separator: " · "))
        }
        return count.map { Text(verbatim: $0) }
    }

    var body: some View {
        viewer.modifier(NativeAttachmentSheetSizing.image)
    }

    private var viewer: some View {
        VStack(spacing: 0) {
            NativeImageZoomView(currentImage:{ model.imageViewerImage },
                label:model.imageViewerPost.map(model.attachmentName) ?? "Image attachment",
                playing:model.imageViewerFrameCount > 1 && !paused && applicationActive,canvas:Color(white: 0.055),
                sourceDimensions: model.imageViewerPost?.file_props?.image,
                didFinishPlayback:{ paused = true },
                previousImage: model.canViewPreviousImage ? { model.moveViewerImage(by: -1) } : nil,
                nextImage: model.canViewNextImage ? { model.moveViewerImage(by: 1) } : nil,
                dismissGallery: model.closeImageViewer, galleryDetail: detail) {
                if model.imageViewerLoading {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading image…").allowsHitTesting(false)
                } else if let error = model.imageViewerError {
                    VStack(spacing: 14) {
                        Image(systemName: "photo.badge.exclamationmark").font(.system(size: 30)).allowsHitTesting(false)
                        Text(error).foregroundColor(NativeChatColors.muted).multilineTextAlignment(.center).allowsHitTesting(false)
                        Button("Try again") { model.retryViewerImage() }.buttonStyle(NativeSendButtonStyle())
                    }.padding(30)
                }
            } status: {
                actions
            }.id(model.attachmentViewerSelectionID)
            if model.imageViewerImage != nil, let error = model.imageViewerError {
                Text(error).font(.nativeDetail).foregroundColor(NativeChatColors.warning).padding(8)
            } else if model.imageViewerQuality == .limitedPreview {
                Text("Showing a limited preview. Save the original to open it in another app.")
                    .font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(8)
            }
            if let error = model.imageHistoryError {
                HStack { Text(error).font(.nativeDetail).foregroundColor(NativeChatColors.warning);Button("Try loading images again") { model.retryImageHistory() } }.padding(8)
            }
            if let post = model.imageViewerPost {
                if !model.messageText(post).isEmpty {
                    NativeGalleryCaption {
                        NativeMessageText(post: post, model: model)
                    }.id(post.id).padding(.bottom, 8)
                }
                NativeMessageSafetyNotice(post: post)
                NativeSaveResult(post: post, model: model).padding(.horizontal, 16).padding(.top, 8)
            }
        }
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
            .environment(\.nativeChatStyle, .dark)
            .onChange(of:model.attachmentViewerSelectionID) { _ in paused = reduceMotion }
            .onAppear { paused = reduceMotion;applicationActive = NSApp.isActive }
            .onChange(of:reduceMotion) {paused = $0}
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) {_ in applicationActive = true}
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) {_ in applicationActive = false}
    }

    private var actions: some View {
        HStack(spacing: 4) {
            if model.imageHistoryLoading {
                ProgressView().controlSize(.small).accessibilityLabel("Finding more images…")
            }
            if model.imageViewerImage != nil && model.imageViewerLoading {
                ProgressView().controlSize(.small).accessibilityLabel("Loading image…")
            } else if model.imageViewerQuality == .preview && model.imageViewerImage != nil {
                let label: LocalizedStringKey = model.imageViewerError == nil ? "Load original" : "Retry original"
                Button { model.viewOriginalImage() } label: {
                    if model.imageViewerError == nil {
                        Text(verbatim: "HD").font(.system(size: 10, weight: .bold)).padding(.horizontal, 3).padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(lineWidth: 1))
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }.accessibilityLabel(label).help(label)
            }
            if model.imageViewerFrameCount > 1 {
                Button { paused.toggle() } label: { Image(systemName: paused ? "play.fill" : "pause.fill") }
                    .accessibilityLabel(paused ? "Play animated image" : "Pause animated image")
                    .keyboardShortcut(.space, modifiers: [])
            }
            if let post = model.imageViewerPost {
                if model.downloading.contains(post.id) {
                    ProgressView().controlSize(.small)
                    Button { NativeCancelSaveClick.perform { model.cancelDownload(postID: post.id) } } label: {
                        Image(systemName: "stop.circle")
                    }.accessibilityLabel("Cancel save").help("Cancel save")
                } else {
                    Button { Task { await model.saveAttachment(post) } } label: { Image(systemName: "square.and.arrow.down") }
                        .accessibilityLabel("Save original").help("Save original").disabled(!model.canStartSavingAttachment(post))
                }
                if model.imageCopy?.postID == post.id {
                    ProgressView().controlSize(.small).accessibilityLabel("Copying image…")
                }
                Menu {
                    Button("Copy image") { Task { await model.copyImage(post) } }
                        .disabled(!model.canStartSavingAttachment(post) || !model.canCopyImage(post) || model.imageCopy?.postID == post.id)
                    Button("Save & open") {
                        Task { await model.saveAttachment(post, openAfterSaving: { NSWorkspace.shared.open($0) }) }
                    }.disabled(!model.canStartSavingAttachment(post))
                    Divider()
                    Button("Open original in new window") {
                        model.originalWindow(for: .current(post), style: style)?.showWindow(nil)
                    }.keyboardShortcut("o", modifiers: .command)
                    Button("Show message") { if model.jumpFromImageViewer() { didJumpToSource?() } }
                        .keyboardShortcut("j", modifiers: [.command, .shift]).disabled(model.isEditingMessage)
                } label: { Image(systemName: "ellipsis").frame(width: 30, height: 30) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More").help("More")
            }
            Button { model.closeImageViewer() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Close image").help("Close image").keyboardShortcut(.cancelAction)
        }.fixedSize()
    }
}

/// Short captions take their natural height. Long captions can be read
/// independently of the image and its navigation controls.
struct NativeGalleryCaption<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content().fixedSize(horizontal: false, vertical: true)
            ScrollView { content() }
        }
        .frame(maxHeight: 88, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .font(.nativeInterface)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

struct NativeAttachmentSheetSizing: ViewModifier {
    let minimum: CGSize
    let ideal: CGSize
    let maximum: CGSize

    static let image = Self(minimum: .init(width: 640, height: 520), ideal: .init(width: 900, height: 650), maximum: .init(width: 1000, height: 780))
    static let document = Self(minimum: .init(width: 660, height: 520), ideal: .init(width: 900, height: 650), maximum: .init(width: 1100, height: 800))
    static let archive = Self(minimum: document.minimum, ideal: .init(width: 940, height: 650), maximum: document.maximum)

    func body(content: Content) -> some View {
        let sized = content.frame(minWidth: minimum.width, idealWidth: ideal.width, maxWidth: maximum.width,
                                  minHeight: minimum.height, idealHeight: ideal.height, maxHeight: maximum.height)
        if #available(macOS 15, *) {
            sized.presentationSizing(.fitted)
        } else {
            sized.background(LegacyAttachmentSheetSizing(minimum: minimum, maximum: maximum)
                .frame(width: 0, height: 0).accessibilityHidden(true))
        }
    }
}

/// Older SwiftUI versions present a document-modal window with a fixed border.
private struct LegacyAttachmentSheetSizing: NSViewControllerRepresentable {
    let minimum: CGSize
    let maximum: CGSize
    func makeNSViewController(context: Context) -> Controller { Controller(minimum: minimum, maximum: maximum) }
    func updateNSViewController(_ controller: Controller, context: Context) {}

    final class Controller: NSViewController {
        private var limits: [NSLayoutConstraint] = []
        private weak var enabledWindow: NSWindow?

        let minimum: CGSize
        let maximum: CGSize
        init(minimum: CGSize, maximum: CGSize) {
            self.minimum = minimum
            self.maximum = maximum
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { return nil }

        override func loadView() { view = NSView() }

        override func viewDidAppear() {
            super.viewDidAppear()
            guard limits.isEmpty, let sheet = view.window, sheet.isSheet, let content = sheet.contentView else { return }
            if !sheet.styleMask.contains(.resizable) {
                sheet.styleMask.insert(.resizable)
                enabledWindow = sheet
            }
            // SwiftUI recomputes window size limits during layout. Constraints on
            // the sheet's content participate in that layout on every resize.
            limits = [content.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum.width),
                      content.heightAnchor.constraint(greaterThanOrEqualToConstant: minimum.height),
                      content.widthAnchor.constraint(lessThanOrEqualToConstant: maximum.width),
                      content.heightAnchor.constraint(lessThanOrEqualToConstant: maximum.height)]
            NSLayoutConstraint.activate(limits)
        }

        override func viewDidDisappear() {
            super.viewDidDisappear()
            NSLayoutConstraint.deactivate(limits)
            limits.removeAll()
            enabledWindow?.styleMask.remove(.resizable)
            enabledWindow = nil
        }
    }
}
