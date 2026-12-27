import AppKit
import Combine
import PDFKit
import SwiftUI

enum NativeOriginalContent {
    case image(NativeViewerImage)
    case pdf(PDFDocument)
}

enum NativeOriginalKind {
    case image, pdf
    var limit: Int { self == .pdf ? NativeDocumentKind.pdf.limit : NativeViewerImage.maximumBytes }

    func decode(_ bytes: Data) async throws -> NativeOriginalContent {
        if self == .pdf { return .pdf(try NativeDocumentContent.decodePDF(bytes)) }
        guard let image = try await NativeViewerImage.load(bytes, original: true) else {
            throw ChatTransferError(interfaceKey: "Could not display this image within the preview limits. Try again, or save the original file to open it.")
        }
        return .image(image)
    }
}

/// An independent reader keeps the selected attachment when its originating sheet closes.
@MainActor final class NativeOriginalAttachmentWindow: NSWindowController, NSWindowDelegate, ObservableObject {
    private(set) var post: ChatPost
    let archiveID: Int64?
    private let isReadable: (ChatPost) -> Bool
    private let validateSource: (ChatPost) async throws -> Void
    private let load: (ChatPost) async throws -> NativeOriginalContent
    private let matches: (ChatPost, ChatPost) -> Bool
    private let didClose: () -> Void
    private var subscriptions = Set<AnyCancellable>()
    private(set) var task: Task<Void, Never>?
    @Published private(set) var display: NativeOriginalContent?
    var image: NativeViewerImage? {
        if case .image(let image) = display { return image }
        return nil
    }
    @Published private(set) var failure: String?
    struct PageRequest: Equatable { let id = UUID(); let number: Int }
    /// The window was open already when a page was asked for.
    @Published var requestedPage: PageRequest?
    private var retired = false

    init(post: ChatPost, archiveID: Int64?, filename: String, style: ChatAppearanceStyle, kind: NativeOriginalKind, initialPage: Int,
         isReadable: @escaping (ChatPost) -> Bool, validateSource: @escaping (ChatPost) async throws -> Void,
         matches: @escaping (ChatPost, ChatPost) -> Bool, load: @escaping (ChatPost) async throws -> NativeOriginalContent,
         didClose: @escaping () -> Void) {
        self.post = post
        self.archiveID = archiveID
        self.isReadable = isReadable
        self.validateSource = validateSource
        self.matches = matches
        self.load = load
        self.didClose = didClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = filename
        window.contentView = NSHostingView(rootView: AnyView(
            OriginalAttachmentView(viewer: self, filename: filename, kind: kind, initialPage: initialPage)
                .environment(\.nativeChatStyle, style)
        ))
        window.contentMinSize = NSSize(width: 460, height: 300)
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func observe(_ model: NativeChatPreviewModel) {
        // Published model changes arrive before the property is assigned.
        model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.checkAccess()
        }.store(in: &subscriptions)
        if let archiveID {
            model.archiveDeletions.$pending.sink { [weak self] records in
                if records.contains(where: { $0.archiveID == archiveID }) { self?.close() }
            }.store(in: &subscriptions)
        } else {
            model.collectionChanges.sink { [weak self] change in
                guard let self, change.channelID == post.channel_id else { return }
                switch change.state {
                case .deleted where change.postID == post.id || change.postID == post.thread_id: close()
                case .updated(let fresh) where fresh.id == post.id:
                    if updateSource(fresh), display != nil, task != nil {
                        // A newer canonical read supersedes an outstanding reconnect check.
                        reload()
                    }
                default: break
                }
            }.store(in: &subscriptions)
        }
        model.collectionResyncs.sink { [weak self] _ in self?.reload() }.store(in: &subscriptions)
    }

    @discardableResult
    func updateSource(_ fresh: ChatPost) -> Bool {
        guard !retired, archiveID == nil, !post.isNewerRevision(than: fresh) else { return false }
        guard matches(post, fresh) else { close(); return false }
        if fresh.isNewerRevision(than: post) { post = fresh }
        return true
    }

    func checkAccess() {
        if !isReadable(post) { close() }
    }

    func openLink(_ url: URL) {
        guard !retired, isReadable(post) else { return }
        NativePDFLinks.open(url)
    }

    func reload() {
        guard !retired, isReadable(post) else { close(); return }
        task?.cancel()
        failure = nil
        let checkingSource = display != nil
        let source = post
        task = Task { [weak self, load, validateSource] in
            defer { if !Task.isCancelled { self?.task = nil } }
            do {
                if checkingSource {
                    try await validateSource(source)
                    try Task.checkCancellation()
                    self?.checkAccess()
                    return
                }
                let content = try await load(source)
                try Task.checkCancellation()
                guard let self, isReadable(post) else { self?.close(); return }
                display = content
            } catch {
                guard let self, !Task.isCancelled else { return }
                guard isReadable(post), !checkingSource || ChatReadReceiptRetry.isTransient(error) else { close(); return }
                failure = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load this attachment. Try again.")
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        retired = true
        task?.cancel()
        task = nil
        subscriptions.removeAll()
        display = nil
        // AppKit can retain the former hosting view after closing the window.
        if let host = window?.contentView as? NSHostingView<AnyView> {
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
        }
        window?.contentView = nil
        didClose()
    }
}

private struct OriginalAttachmentView: View {
    @ObservedObject var viewer: NativeOriginalAttachmentWindow
    let filename: String
    let kind: NativeOriginalKind
    let initialPage: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var paused = false
    @State private var active = NSApp.isActive

    var body: some View {
        VStack(spacing: 0) {
            if viewer.display != nil, viewer.failure != nil {
                HStack {
                    Text(kind == .pdf ? "Could not check the original PDF." : "Could not check the original image.")
                    Button("Try again") { viewer.reload() }
                }.padding(8)
            }
            if kind == .pdf {
                if case .pdf(let document) = viewer.display {
                    DetachedPDFReader(document: document, initialPage: initialPage, requestedPage: viewer.requestedPage, openLink: viewer.openLink)
                } else { loadingOrFailure.frame(maxWidth: .infinity, maxHeight: .infinity) }
            } else {
                NativeImageZoomView(currentImage: { viewer.image?.image }, label: filename,
                                    playing: active && !paused && (viewer.image?.frameCount ?? 0) > 1,
                                    canvas: NativeChatColors.canvas, sourceDimensions: viewer.post.file_props?.image, didFinishPlayback: { paused = true }) {
                    loadingOrFailure
                } status: {
                    if let display = viewer.image {
                        if display.frameCount > 1 {
                            Button(paused ? "Play" : "Pause") { paused.toggle() }.keyboardShortcut(.space, modifiers: [])
                        }
                        Text(display.isFallbackPreview ? "Preview image" : "Original image")
                    }
                }
                .onAppear { paused = reduceMotion; active = NSApp.isActive }
                .onChange(of: reduceMotion) { paused = $0 }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in active = true }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in active = false }
            }
        }
        .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
    }

    @ViewBuilder private var loadingOrFailure: some View {
        if let failure = viewer.failure {
            VStack {
                Text(failure).multilineTextAlignment(.center)
                Button("Try again") { viewer.reload() }
            }.padding()
        } else { ProgressView(kind == .pdf ? "Loading document…" : "Loading image…") }
    }
}

private struct DetachedPDFReader: View {
    weak var document: PDFDocument?
    let initialPage: Int
    let requestedPage: NativeOriginalAttachmentWindow.PageRequest?
    let openLink: (URL) -> Void
    @State private var page = 1
    @State private var command = NativePDFCommand()
    @State private var findRequest = 0
    @State private var password = ""
    @State private var unlockFailed = false
    @State private var unlocked = false

    var body: some View {
        if document?.isLocked == true && !unlocked {
            VStack(spacing: 12) {
                Text("This PDF needs a password.").font(.nativeHeading)
                SecureField("PDF password", text: $password).frame(width: 260).onSubmit(unlock)
                if unlockFailed { Text("That password did not unlock this PDF.").foregroundColor(NativeChatColors.warning) }
                Button("Unlock PDF", action: unlock)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let document {
            VStack(spacing: 0) {
                HStack {
                    NativePDFPagePicker(document: document, page: page, command: $command)
                    Spacer()
                    NativePDFControls(document: document, command: $command, page: page, findRequest: $findRequest)
                }.buttonStyle(NativeToolbarButtonStyle()).padding(12)
                Divider()
                NativeSearchablePDF(document: document, command: command, page: $page,
                                    findRequest: findRequest, initialPage: requestedPage?.number ?? initialPage, openLink: openLink)
                    .onChange(of: requestedPage) { request in
                        if let request { command = .init(action: .goToPage(request.number), targetDocument: document) }
                    }
            }
        }
    }

    private func unlock() {
        guard let document else { return }
        unlocked = document.unlock(withPassword: password)
        password = ""
        unlockFailed = !unlocked
    }
}
