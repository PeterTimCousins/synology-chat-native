import AppKit
import PDFKit
import SwiftUI

enum NativeDocumentKind:Equatable {
    case text,pdf,audio,video,quickLook
    var limit:Int { switch self { case .text:return 2 * 1024 * 1024;case .pdf,.quickLook:return 32 * 1024 * 1024;case .audio,.video:return 128 * 1024 * 1024 } }
    var isMedia:Bool { self == .audio || self == .video }
    static func forAttachment(_ file: ChatFileProperties?, filename: String) -> Self? {
        if file?.is_snippet == true { return .text }
        // TypeScript and TV recordings share this ending.
        if (filename as NSString).pathExtension.lowercased() == "ts",
           file?.mediaType?.hasPrefix("video/") == true || (file?.size ?? 0) > Int64(Self.text.limit) { return nil }
        return forFilename(previewFilename(filename, file: file))
    }

    /// Use the NAS format for decoding an extensionless attachment, keeping its
    /// original name for display and export.
    static func previewFilename(_ filename: String, file: ChatFileProperties?) -> String {
        // "Scan 2026.12.24" and "Minutes v1. final" have a dot, but no type.
        let ending = (filename as NSString).pathExtension
        guard ending.isEmpty || ending.contains(" ") || ending.utf8.allSatisfy({ (48...57).contains($0) }) else { return filename }
        switch file?.mediaType {
        case "pdf", "application/pdf": return "attachment.pdf"
        case "txt", "text/plain": return "attachment.txt"
        case "mp3", "audio/mpeg", "audio/mp3": return "attachment.mp3"
        case "aac", "audio/aac": return "attachment.aac"
        case "mp4", "video/mp4": return "attachment.mp4"
        default: return filename
        }
    }

    static func forFilename(_ name:String) -> Self? {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "pdf" { return .pdf }
        if NativeOfficePreviewFormat.supportedExtensions.contains(ext) { return .quickLook }
        if ["mp4","m4v","mov","webm"].contains(ext) { return .video }
        if ["mp3","m4a","aac","wav","aif","aiff","flac","ogg","opus","caf"].contains(ext) { return .audio }
        if ["txt","md","csv","tsv","log","json","xml","yaml","yml","ini","conf","swift","js","css","html","py","sql","go","rs","sh","bash","zsh","ts","tsx","jsx","rb","java","c","h","cc","cpp","hpp","cs","kt","kts","php","m","mm","pl","lua","r","dart","scala","vue","scss","less","toml","cfg","properties","env","gradle","bat","ps1","diff","patch","rst","tex","srt","vtt","graphql","proto"].contains(ext) { return .text }
        return nil
    }
}
enum NativeDocumentContent {
    case text(String),pdf(PDFDocument),media(NativeMediaPlayback),quickLook(NativeOfficePreview)
    @MainActor static func load(_ data:Data,kind:NativeDocumentKind,filename:String,isSnippet:Bool = false) async throws -> Self {
        if kind == .audio || kind == .video { return .media(try await NativeMediaPlayback.load(data,kind:kind,filename:filename)) }
        if kind == .quickLook { return .quickLook(try NativeOfficePreview.load(data,filename:filename)) }
        return try decode(data,kind:kind,isSnippet:isSnippet)
    }
    @MainActor func dispose() {
        if case .media(let media) = self { media.dispose() }
        if case .quickLook(let document) = self { document.dispose() }
    }
    static func decode(_ data:Data,kind:NativeDocumentKind,isSnippet:Bool = false) throws -> Self {
        guard data.count <= kind.limit else { throw ChatTransferError(interfaceKey:"This document is too large to preview. Save the original to open it.") }
        guard kind == .text || kind == .pdf else { throw ChatAPIError.invalidResponse }
        if kind == .pdf {
            return .pdf(try decodePDF(data))
        }
        guard let text = NativePlainText.decodeFile(data, preserveUTF8Mark: isSnippet) else {
            throw ChatTransferError(interfaceKey:"This file is binary or uses an unsupported text encoding. Save the original to open it.")
        }
        return .text(text)
    }

    static func decodePDF(_ data: Data) throws -> PDFDocument {
        guard data.count <= NativeDocumentKind.pdf.limit else {
            throw ChatTransferError(interfaceKey: "This document is too large to preview. Save the original to open it.")
        }
        guard data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil, let document = PDFDocument(data: data),
              document.isLocked || document.pageCount > 0 else {
            throw ChatTransferError(interfaceKey: "This file could not be read as a PDF. Save the original to open it.")
        }
        return document
    }

}

struct NativeDocumentPreview:View {
    @ObservedObject var model:NativeChatPreviewModel
    @Environment(\.nativeChatStyle) private var style
    var didJumpToSource:(()->Void)? = nil
    var sourceContextLabel:String = "Search result"
    @State private var wrap = true
    @State private var findRequest = 0
    @State private var pdfCommand = NativePDFCommand()
    @State private var page = 1
    @State private var password = ""
    @State private var unlockFailure:String?
    @State private var unlockRevision = UUID()
    @State private var searchingPDF = false
    var body:some View {
        GeometryReader { geometry in
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:kind == .audio ? "waveform" : kind == .video ? "play.rectangle" : "doc.text").foregroundColor(NativeChatColors.muted)
                VStack(alignment:.leading,spacing:3) {
                    Text(model.documentPreviewPost.map(model.attachmentName) ?? "Document").font(.nativeHeading).lineLimit(1).truncationMode(.middle)
                    if case .pdf(let pdf) = model.documentPreviewContent,!pdf.isLocked {
                        NativePDFPagePicker(document: pdf, page: page, command: $pdfCommand)
                            .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    } else { Text(kind?.isMedia == true ? "Media player" : "Document preview").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                    if model.searchDocumentOwner != nil,let post = model.documentPreviewPost,let channel = model.channels.first(where:{ $0.id == post.channel_id }) {
                        Text(sourceContextLabel + " · " + model.title(channel)).font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(1)
                    }
                }.frame(minWidth:0,maxWidth:.infinity,alignment:.leading).layoutPriority(-1)
                HStack(spacing:12) {
                Button("Show message") { if model.jumpFromDocumentPreview() { didJumpToSource?() } }
                    .keyboardShortcut("j",modifiers:[.command,.shift])
                    .disabled(model.documentPreviewPost == nil || model.isEditingMessage)
                if case .text = model.documentPreviewContent {
                    Toggle("Wrap lines",isOn:$wrap).toggleStyle(.checkbox).font(.nativeInterface)
                    Button { findRequest += 1 } label: { Image(systemName:"magnifyingglass") }.accessibilityLabel("Find in document").keyboardShortcut("f",modifiers:.command)
                }
                if case .pdf(let pdf) = model.documentPreviewContent,!pdf.isLocked {
                    NativePDFControls(document: pdf, command: $pdfCommand, page: page, findRequest: $findRequest)
                }
                if kind == .pdf, let post = model.documentPreviewPost {
                    Button {
                        model.originalWindow(for: .current(post), style: style, initialPage: page)?.showWindow(nil)
                    } label: { Image(systemName: "macwindow.badge.plus") }
                    .accessibilityLabel("Open PDF in new window").help("Open PDF in new window")
                    .keyboardShortcut("o", modifiers: .command)
                }
                Button { model.closeDocumentPreview() } label: { Image(systemName:"xmark") }.accessibilityLabel(kind?.isMedia == true ? "Close media player" : "Close document").keyboardShortcut(searchingPDF ? nil : .cancelAction)
                }.fixedSize(horizontal:true,vertical:false)
            }.buttonStyle(NativeToolbarButtonStyle()).padding(16)
            Divider().overlay(NativeChatColors.separator)
            ZStack {
                NativeChatColors.canvas
                if model.documentPreviewLoading { ProgressView(kind?.isMedia == true ? "Loading media…" : "Loading document…") }
                else if let failure = model.documentPreviewError {
                    VStack(spacing:14) {
                        Image(systemName:"doc.badge.exclamationmark").font(.system(size:30))
                        Text(failure).foregroundColor(NativeChatColors.muted).multilineTextAlignment(.center)
                        Button("Try again") { model.retryDocumentPreview() }.buttonStyle(NativeSendButtonStyle())
                    }.padding(30)
                } else if let content = model.documentPreviewContent {
                    switch content {
                    case .quickLook(let document): NativeOfficePreviewView(document:document).id(ObjectIdentifier(document))
                    case .media(let media):NativeMediaPlayerView(playback:media,retry:{ model.retryDocumentPreview() })
                    case .text(let text):
                        if model.documentPreviewPost?.file_props?.is_snippet == true { NativeCodeEditor(text:.constant(text),filename:model.documentPreviewPost.map(model.attachmentName) ?? "Untitled.txt",editable:false,wrap:wrap,findRequest:findRequest,label:"Document text",searching:$searchingPDF) }
                        else { NativeTextDocumentView(text:text,wrap:wrap,findRequest:findRequest,searching:$searchingPDF) }
                    case .pdf(let pdf):
                        if pdf.isLocked {
                            VStack(spacing:14) {
                                Image(systemName:"lock.doc").font(.system(size:30)).foregroundColor(NativeChatColors.muted)
                                Text("This PDF needs a password.").font(.nativeHeading)
                                SecureField("PDF password",text:$password).textFieldStyle(.nativeDialog).frame(width:280).onSubmit { unlock(pdf) }
                                if let unlockFailure { Text(unlockFailure).foregroundColor(NativeChatColors.warning).font(.nativeInterface) }
                                Button("Unlock PDF") { unlock(pdf) }.buttonStyle(NativeSendButtonStyle())
                            }.id(unlockRevision)
                        } else {
                            NativeSearchablePDF(document:pdf,command:pdfCommand,page:$page,findRequest:findRequest,searching:$searchingPDF,openLink:{ url in
                                guard let post = model.documentPreviewPost,model.canRead(post.channel_id) else { return }
                                NativePDFLinks.open(url)
                            }).id(ObjectIdentifier(pdf))
                        }
                    }
                }
            }
            Divider().overlay(NativeChatColors.separator)
            if let post = model.documentPreviewPost { NativeSaveResult(post:post,model:model).padding(.horizontal,16).padding(.top,8) }
            HStack(spacing:12) {
                if let post = model.documentPreviewPost {
                    Text(verbatim: model.plainMessageText(post)).font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(2)
                        .frame(minWidth:0,maxWidth:.infinity,alignment:.leading).layoutPriority(-1)
                    HStack(spacing:12) {
                    if model.downloading.contains(post.id) {
                        ProgressView().controlSize(.small)
                        Button("Cancel save") { NativeCancelSaveClick.perform { model.cancelDownload(postID:post.id) } }
                    } else {
                        Group {
                            Button("Save original") { Task { await model.saveAttachment(post) } }
                            Button("Save & open") { Task { await model.saveAttachment(post,openAfterSaving:{ NSWorkspace.shared.open($0) }) } }
                        }.disabled(!model.canStartSavingAttachment(post))
                    }
                    }.fixedSize(horizontal:true,vertical:false)
                }
            }.buttonStyle(NativeToolbarButtonStyle()).padding(16)
        }.frame(width:geometry.size.width,height:geometry.size.height)
        }.modifier(NativeAttachmentSheetSizing.document)
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
            .onDisappear { password = "" }
            .onChange(of:model.documentPreviewPost?.id) { _ in password = "";unlockFailure = nil;page = 1;findRequest = 0;pdfCommand = NativePDFCommand();unlockRevision = UUID() }
    }
    private var kind:NativeDocumentKind? { model.documentPreviewPost.flatMap { model.documentKind($0) } }
    private func unlock(_ pdf:PDFDocument) {
        if pdf.unlock(withPassword:password) { password = "";unlockFailure = nil;unlockRevision = UUID() }
        else { unlockFailure = "That password did not unlock this PDF." }
    }
}

@MainActor struct NativeTextReadingPosition {
    let character: Int
    let offset: NSPoint

    init?(in view: NSTextView, changingWrapTo wrap: Bool) {
        guard view.textContainer?.widthTracksTextView != wrap else { return nil }
        self.init(in: view)
    }

    init?(in view: NSTextView) {
        // `visibleRect` also leaves out what an outer page hides, which is not scrolling inside this view.
        let visible = view.enclosingScrollView?.documentVisibleRect ?? view.visibleRect
        guard !visible.isEmpty, visible.minY > 0 || visible.minX > 0,
              let layout = view.layoutManager, let container = view.textContainer,
              layout.numberOfGlyphs > 0 else { return nil }
        let origin = view.textContainerOrigin
        let point = NSPoint(x: visible.minX - origin.x, y: visible.minY - origin.y)
        // Sample inside the text margin in both layouts. On a round trip, the
        // leading margin can otherwise select the end of the previous wrapped line.
        let sample = NSPoint(x: visible.minX + container.lineFragmentPadding + 0.5, y: point.y)
        let glyph = layout.glyphIndex(for: sample, in: container)
        guard glyph < layout.numberOfGlyphs else { return nil }
        character = layout.characterIndexForGlyph(at: glyph)
        let bounds = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        offset = NSPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
    }

    func restore(in view: NSTextView, scroll: NSScrollView, settleDocument: Bool = false) {
        guard let layout = view.layoutManager, let container = view.textContainer,
              character < (layout.textStorage?.length ?? 0) else { return }
        if settleDocument {
            // Wrapping changes and syntax highlighting can invalidate the entire document.
            layout.ensureLayout(for: container)
        } else {
            // Finish layout through the viewport and the next screenful. Otherwise
            // drawing below the anchor can resize the text view and scroll it again.
            layout.ensureLayout(forCharacterRange: NSRange(location: character, length: 1))
            let anchor = layout.glyphIndexForCharacter(at: character)
            let fragment = layout.lineFragmentRect(forGlyphAt: anchor, effectiveRange: nil)
            let nearby = NSRect(x: 0, y: fragment.minY, width: view.bounds.width, height: 2 * scroll.contentSize.height)
            layout.ensureLayout(forBoundingRect: nearby, in: container)
        }
        let glyph = layout.glyphIndexForCharacter(at: character)
        let bounds = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let origin = view.textContainerOrigin
        let point = NSPoint(x: container.widthTracksTextView ? 0 : origin.x + bounds.minX + offset.x,
                            y: origin.y + bounds.minY + offset.y)
        scroll.contentView.scroll(to: point)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

class NativeTextReaderScrollView: NSScrollView {
    /// The page reaches under the title bar. macOS would otherwise reserve space for it here and hide the content.
    override var automaticallyAdjustsContentInsets: Bool { get { false } set { super.automaticallyAdjustsContentInsets = false } }
    private var dragPosition: NativeTextReadingPosition?
    /// Told a moment later, because the bar can open while SwiftUI is updating.
    var searching: Binding<Bool>?
    override var isFindBarVisible: Bool {
        didSet { if isFindBarVisible != oldValue { reportSearching(isFindBarVisible) } }
    }
    func reportSearching(_ value: Bool) {
        guard let searching else { return }
        DispatchQueue.main.async { if searching.wrappedValue != value { searching.wrappedValue = value } }
    }
    /// Escape in the text closes the search first. False when there is none.
    func closeFindBar() -> Bool {
        guard isFindBarVisible, let view = documentView as? NSTextView else { return false }
        let action = NSMenuItem(); action.tag = NSTextFinder.Action.hideFindInterface.rawValue
        view.performTextFinderAction(action)
        return true
    }

    private var wrappedReader: NSTextView? {
        guard let view = documentView as? NSTextView, !view.isEditable,
              view.textContainer?.widthTracksTextView == true else { return nil }
        return view
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        // Keep the original character through all widths of a single drag. The
        // first visible character of its wrapped line may change on every step.
        dragPosition = wrappedReader.flatMap { NativeTextReadingPosition(in: $0) }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        resetResizePosition()
    }

    func resetResizePosition() { dragPosition = nil }

    override func scrollWheel(with event: NSEvent) {
        resetResizePosition()
        super.scrollWheel(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        guard newSize.width != frame.width, let view = wrappedReader,
              let position = dragPosition ?? NativeTextReadingPosition(in: view) else {
            super.setFrameSize(newSize)
            return
        }
        super.setFrameSize(newSize)
        position.restore(in: view, scroll: self)
    }
}

private final class NativeReaderTextView: NSTextView {
    override func cancelOperation(_ sender: Any?) {
        if (enclosingScrollView as? NativeTextReaderScrollView)?.closeFindBar() != true { nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender) }
    }
}

struct NativeTextDocumentView:NSViewRepresentable {
    let text:String
    let wrap:Bool
    let findRequest:Int
    var searching:Binding<Bool>? = nil
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context:Context) -> NSScrollView {
        let scroll = NativeTextReaderScrollView();scroll.drawsBackground = false;scroll.hasVerticalScroller = true;scroll.hasHorizontalScroller = true;scroll.autohidesScrollers = true
        scroll.searching = searching
        let view = NativeReaderTextView();view.isEditable = false;view.isSelectable = true;view.isRichText = false;view.drawsBackground = false
        view.font = .monospacedSystemFont(ofSize:13,weight:.regular);view.textColor = NSColor.labelColor;view.textContainerInset = NSSize(width:20,height:20)
        view.isVerticallyResizable = true;view.maxSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        view.usesFindBar = true;view.string = text;view.setAccessibilityLabel("Document text")
        scroll.documentView = view;return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.string != text {
            (scroll as? NativeTextReaderScrollView)?.resetResizePosition()
            view.string = text
        }
        Self.updateLayout(of:scroll,wrap:wrap)
        if context.coordinator.findRequest != findRequest {
            context.coordinator.findRequest = findRequest
            let action = NSMenuItem();action.tag = NSTextFinder.Action.showFindInterface.rawValue
            view.performTextFinderAction(action)
        }
    }
    static func updateLayout(of scroll:NSScrollView,wrap:Bool) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.textContainer?.widthTracksTextView != wrap { (scroll as? NativeTextReaderScrollView)?.resetResizePosition() }
        let position = NativeTextReadingPosition(in: view, changingWrapTo: wrap)
        view.isHorizontallyResizable = !wrap;view.autoresizingMask = wrap ? [.width] : []
        scroll.hasHorizontalScroller = !wrap
        view.textContainer?.widthTracksTextView = wrap
        if wrap {
            // Re-enabling width tracking does not shrink an already expanded
            // document until the next resize. Restore the viewport immediately.
            let width = max(1,scroll.contentSize.width)
            view.setFrameSize(NSSize(width:width,height:view.frame.height))
            view.textContainer?.containerSize = NSSize(width:max(1,width-2*view.textContainerInset.width),height:CGFloat.greatestFiniteMagnitude)
            scroll.contentView.scroll(to:NSPoint(x:0,y:scroll.contentView.bounds.origin.y))
            scroll.reflectScrolledClipView(scroll.contentView)
        } else {
            view.textContainer?.containerSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        }
        if let layout = view.layoutManager,let container = view.textContainer {
            layout.ensureLayout(for:container)
            let used = layout.usedRect(for:container),inset = view.textContainerInset
            let width = wrap ? max(1,scroll.contentSize.width) : max(scroll.contentSize.width,used.maxX+2*inset.width)
            view.setFrameSize(NSSize(width:width,height:max(scroll.contentSize.height,used.maxY+2*inset.height)))
            position?.restore(in: view, scroll: scroll, settleDocument: true)
        }
    }

    static func dismantleNSView(_ scroll:NSScrollView,coordinator:Coordinator) {
        (scroll as? NativeTextReaderScrollView)?.reportSearching(false)
        (scroll.documentView as? NSTextView)?.string = ""
    }
    final class Coordinator { var findRequest = 0 }
}

struct NativePDFCommand {
    enum Action { case none,stepPage(Int),zoomIn,zoomOut,fit,goToPage(Int) }
    let id = UUID()
    var action = Action.none
    weak var targetDocument: PDFDocument?
}

struct NativePDFPagePicker: View {
    private weak var document: PDFDocument?
    private let pageCount: Int
    let page: Int
    @Binding var command: NativePDFCommand
    @State private var showing = false
    @State private var entry = ""
    @FocusState private var editing: Bool

    init(document: PDFDocument, page: Int, command: Binding<NativePDFCommand>) {
        self.document = document
        self.pageCount = document.pageCount
        self.page = page
        self._command = command
    }

    var body: some View {
        Button {
            entry = ""
            showing = true
        } label: {
            HStack(spacing: 4) {
                Text("Page \(page) of \(pageCount)").lineLimit(1)
                Image(systemName: "chevron.down").imageScale(.small)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Go to PDF page")
        .accessibilityValue(Text("Page \(page) of \(pageCount)"))
        .help("Go to page")
        .keyboardShortcut("g", modifiers: [.option, .command])
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Go to page").font(.nativeHeading)
                HStack {
                    TextField("1–\(pageCount)", text: $entry)
                        .textFieldStyle(.nativeDialog).frame(width: 100)
                        .accessibilityLabel("Page number")
                        .focused($editing).onSubmit(go)
                    Button("Go", action: go).buttonStyle(.bordered).disabled(destination == nil)
                }
            }.padding(12).onAppear { editing = true }.onExitCommand { showing = false }
        }
        .onChange(of: document.map(ObjectIdentifier.init)) { _ in showing = false }
    }

    private var destination: Int? {
        let digits = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(digits), number > 0, number <= pageCount else { return nil }
        return number
    }

    private func go() {
        guard showing, let document, let number = destination else { return }
        command = NativePDFCommand(action: .goToPage(number), targetDocument: document)
        showing = false
    }
}

struct NativePDFControls: View {
    weak var document: PDFDocument?
    @Binding var command: NativePDFCommand
    let page: Int
    @Binding var findRequest: Int
    var archived = false

    var body: some View {
        Group {
            Button { findRequest += 1 } label: { Image(systemName: "magnifyingglass") }
                .accessibilityLabel(archived ? "Find in archived PDF" : "Find in PDF").keyboardShortcut("f", modifiers: .command)
            Button { command = .init(action: .stepPage(-1), targetDocument: document) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel(archived ? "Previous archived PDF page" : "Previous PDF page").disabled(page <= 1)
            Button { command = .init(action: .stepPage(1), targetDocument: document) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel(archived ? "Next archived PDF page" : "Next PDF page").disabled(page >= (document?.pageCount ?? 0))
            Button { command = .init(action: .zoomOut) } label: { Image(systemName: "minus.magnifyingglass") }
                .accessibilityLabel(archived ? "Zoom out archived PDF" : "Zoom out PDF")
                .help("Zoom PDF out (Control–Command–Minus)")
            Button { command = .init(action: .zoomIn) } label: { Image(systemName: "plus.magnifyingglass") }
                .accessibilityLabel(archived ? "Zoom in archived PDF" : "Zoom in PDF")
                .help("Zoom PDF in (Control–Command–Plus or Equals)")
            Button("Fit") { command = .init(action: .fit) }
                .help("Fit PDF to window (Control–Command–0). Use Control–Command–1 for actual size.")
        }
    }
}

private final class NativePDFFindOutline: NSView {
    weak var reader: PDFView?
    weak var page: PDFPage?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let reader, let page, let match = reader.highlightedSelections?.first,
              match.pages.contains(where: { $0 === page }) else { return }
        let width = convert(NSSize(width: 1.5, height: 1.5), from: reader).width
        for line in match.selectionsByLine() {
            let rect = convert(reader.convert(line.bounds(for: page), from: page), from: reader)
            guard !rect.isEmpty, rect.intersects(dirtyRect) else { continue }
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: -width, dy: 0), xRadius: width, yRadius: width)
            NSColor.systemYellow.withAlphaComponent(0.18).setFill()
            path.fill()
            NSColor.systemOrange.setStroke()
            path.lineWidth = width
            path.stroke()
        }
    }
}

private final class NativeAttachmentPDFView: PDFView, PDFPageOverlayViewProvider {
    private let findOutlines = NSHashTable<NativePDFFindOutline>.weakObjects()

    override var highlightedSelections: [PDFSelection]? {
        didSet { for outline in findOutlines.allObjects { outline.needsDisplay = true } }
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? {
        NativePDFDocumentView.lockForms(on: page)
        let outline = NativePDFFindOutline()
        outline.reader = view
        outline.page = page
        outline.setAccessibilityElement(false)
        findOutlines.add(outline)
        return outline
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusIfAvailable()
    }

    func focusIfAvailable() {
        guard document != nil, let window, window.attachedSheet == nil,
              window.firstResponder == nil || window.firstResponder === window else { return }
        window.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        guard autoScales, document != nil else { return }
        let fit = scaleFactorForSizeToFit
        guard fit.isFinite, fit > 0, fit < minScaleFactor else { return }
        // PDFKit's default 10% minimum can crop large drawings even in Fit mode.
        minScaleFactor = fit
        autoScales = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, let document, !document.isLocked,
              let action = NativeViewerZoomKeys.action(characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags)
        else { return super.performKeyEquivalent(with: event) }

        let editing = NativeViewerZoomKeys.editingState(window.firstResponder)
        guard !editing.editable, !editing.markedText else { return super.performKeyEquivalent(with: event) }
        switch action {
        case .zoomIn: zoomIn(nil)
        case .zoomOut: zoomOut(nil)
        case .fit: autoScales = true
        case .actualSize:
            autoScales = false
            scaleFactor = 1
        }
        return true
    }
}

struct NativePDFDocumentView:NSViewRepresentable {
    // SwiftUI caches representable values after dismantling their AppKit views.
    // The preview owns the document for as long as the user can read it.
    weak var document:PDFDocument?
    let command:NativePDFCommand
    @Binding var page:Int
    var initialPage = 1
    weak var findSelection: PDFSelection? = nil
    var showingFind = false
    let openLink:(URL)->Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context:Context) -> PDFView {
        let view = NativeAttachmentPDFView();view.backgroundColor = NSColor(calibratedWhite:0.12,alpha:1);view.displayMode = .singlePage
        view.delegate = context.coordinator
        view.pageOverlayViewProvider = view
        context.coordinator.observer = NotificationCenter.default.addObserver(forName:.PDFViewPageChanged,object:view,queue:.main) { [weak coordinator = context.coordinator, weak view] _ in
            if let view { coordinator?.schedulePageUpdate(from: view) }
        }
        displayDocument(in: view)
        return view
    }
    /// Only the original file can be saved from here, so a form does not take text it would lose.
    static func lockForms(on page: PDFPage) {
        for field in page.annotations where field.type == PDFAnnotationSubtype.widget.rawValue.replacingOccurrences(of: "/", with: "") && !field.isReadOnly { field.isReadOnly = true }
    }
    private func displayDocument(in view: PDFView) {
        if let document, !document.isLocked, document.pageCount > 0, let first = document.page(at: min(max(1, initialPage), document.pageCount) - 1) { Self.lockForms(on: first) }
        view.document = document
        view.autoScales = true
        guard let document, document.pageCount > 0,
              let page = document.page(at: min(max(1, initialPage), document.pageCount) - 1) else { return }
        // PDFKit can report a current page before installing its drawing tiles.
        view.go(to: page)
    }
    func updateNSView(_ view:PDFView,context:Context) {
        let closedFind = context.coordinator.parent.showingFind && !showingFind
        context.coordinator.parent = self
        if view.document !== document { displayDocument(in: view) }
        if closedFind {
            // The Find field editor resigns after SwiftUI removes its text field.
            DispatchQueue.main.async { [weak reader = view as? NativeAttachmentPDFView, weak coordinator = context.coordinator] in
                guard coordinator?.parent.showingFind == false else { return }
                reader?.focusIfAvailable()
            }
        }
        if context.coordinator.findSelection !== findSelection {
            context.coordinator.findSelection = findSelection
            if let selection = findSelection, let target = selection.pages.first, target.document === document {
                // In single-page mode PDFKit can update the counter without drawing
                // the new page when it jumps straight to an off-page selection.
                if view.currentPage !== target { view.go(to: target) }
                selection.color = NSColor.findHighlightColor.withAlphaComponent(0.55)
                view.highlightedSelections = [selection]
                view.setCurrentSelection(selection, animate: false)
                view.go(to: selection.bounds(for: target), on: target)
            } else {
                view.highlightedSelections = nil
                view.clearSelection()
            }
        }
        guard context.coordinator.command != command.id else { return }
        context.coordinator.command = command.id
        switch command.action {
        case .none:break
        case .stepPage(let direction):
            if let document, document === command.targetDocument, let current = view.currentPage,
               direction == -1 || direction == 1 {
                let index = document.index(for: current)
                if index != NSNotFound { goToPage(at: index + direction, in: view) }
            }
        case .zoomIn:view.zoomIn(nil)
        case .zoomOut:view.zoomOut(nil)
        case .fit:view.autoScales = true
        case .goToPage(let number):
            if let document, document === command.targetDocument, number > 0 {
                goToPage(at: number - 1, in: view)
            }
        }
        context.coordinator.schedulePageUpdate(from: view)
    }

    private func goToPage(at index: Int, in view: PDFView) {
        guard let document = view.document, (0..<document.pageCount).contains(index),
              let target = document.page(at: index) else { return }
        // Install the page first so PDFKit paints it, then align its displayed corner at the current zoom.
        view.go(to: target)
        let bounds = view.convert(target.bounds(for: view.displayBox), from: target)
        let topLeft = NSPoint(x: bounds.minX, y: view.isFlipped ? bounds.minY : bounds.maxY)
        view.go(to: PDFDestination(page: target, at: view.convert(topLeft, to: target)))
    }
    static func dismantleNSView(_ view:PDFView,coordinator:Coordinator) {
        if let observer = coordinator.observer { NotificationCenter.default.removeObserver(observer) };coordinator.observer = nil
        coordinator.findSelection = nil
        view.highlightedSelections = nil
        view.clearSelection()
        view.pageOverlayViewProvider = nil
        view.document = nil;view.delegate = nil
    }
    final class Coordinator:NSObject,PDFViewDelegate {
        var parent:NativePDFDocumentView
        var observer:NSObjectProtocol?
        var findSelection: PDFSelection?
        var command:UUID?
        init(_ parent:NativePDFDocumentView) { self.parent = parent }
        func schedulePageUpdate(from view: PDFView) {
            // PDFKit posts page notifications synchronously during SwiftUI updates.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, let document = view.document, document === self.parent.document,
                      let current = view.currentPage else { return }
                let number = document.index(for: current) + 1
                if self.parent.page != number { self.parent.page = number }
            }
        }
        func pdfViewWillClick(onLink sender:PDFView,with url:URL) { parent.openLink(url) }
        func pdfViewOpenPDF(_ sender:PDFView,forRemoteGoToAction action:PDFActionRemoteGoTo) { }
    }
}
