import AppKit
import PDFKit
import SwiftUI

struct NativeArchiveAttachmentTarget:Identifiable {
    let archive:ChatArchive
    let post:ChatPost
    var id:String { "\(archive.id):\(post.id)" }
}
// SwiftUI can retain previous @State values while the window is attached.
private final class ArchiveImagePreview: ObservableObject {
    @Published var image: NativeViewerImage?
}

struct NativeArchiveAttachmentView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let kind:ChatArchiveKind
    let name:String
    let archive:ChatArchive
    private let images: [ChatPost]
    let rootID: Int64?
    let hasOlder: Bool
    let hasNewer: Bool
    let loadPage: (ChatArchivePageDirection, Bool) async throws -> ChatPost?
    let showMessage: (ChatPost) -> Void
    @State private var current:ChatPost
    @Environment(\.dismiss) private var dismiss
    @State private var pagingTask: Task<Void,Never>?
    @State private var retryDirection: ChatArchivePageDirection?
    @State private var mediaRetryState: NativeMediaPlayback.RetryState?
    @State private var content:NativeDocumentContent?
    @StateObject private var imagePreview = ArchiveImagePreview()
    @Environment(\.nativeChatStyle) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var paused = false
    @State private var applicationActive = false
    @State private var loading = false
    @State private var failure:String?
    @State private var saveFailure:String?
    @State private var saved:String?
    @State private var saving = false
    @State private var transferring = false
    @State private var previewTask:Task<Void,Never>?
    @State private var saveTask:Task<Void,Never>?
    @State private var panel:NSSavePanel?
    @State private var request = UUID()
    @State private var session = -1
    @State private var wrap = true
    @State private var findRequest = 0
    @State private var pdfCommand = NativePDFCommand()
    @State private var page = 1
    @State private var password = ""
    @State private var unlockFailure = false
    @State private var pdfRevision = 0
    @State private var searchingPDF = false
    init(model:NativeChatPreviewModel,kind:ChatArchiveKind,name:String,archive:ChatArchive,post:ChatPost,context:[ChatPost],
         rootID: Int64?, hasOlder: Bool, hasNewer: Bool, loadPage: @escaping (ChatArchivePageDirection, Bool) async throws -> ChatPost?, showMessage: @escaping (ChatPost) -> Void) {
        self.rootID = rootID;self.hasOlder = hasOlder;self.hasNewer = hasNewer;self.loadPage = loadPage
        self.model = model;self.kind = kind;self.name = name;self.archive = archive;self.images = context.filter { model.isArchiveImage($0,archive:archive) };self.showMessage = showMessage;_current = State(initialValue:post)
    }
    private var filename: String { model.archiveFilename(current,archive:archive) }
    private var documentKind: NativeDocumentKind? {
        let kind: NativeDocumentKind? = NativeDocumentKind.forAttachment(current.file_props, filename: filename)
        return archive.props.channel.encrypted && kind == .quickLook ? nil : kind
    }
    private var position: Int? { images.firstIndex { $0.id == current.id } }
    private func needsPage(_ direction: ChatArchivePageDirection, at position: Int) -> Bool {
        switch direction {
        case .older:
            return hasOlder && current.id != rootID && (position == 0 || images[position - 1].id == rootID)
        case .newer:
            if current.id == rootID && hasOlder { return true }
            return hasNewer && position == images.count - 1
        }
    }

    private func canMove(_ direction: ChatArchivePageDirection, at position: Int) -> Bool {
        guard !saving else { return false }
        return needsPage(direction,at:position) ? pagingTask == nil : images.indices.contains(position + direction.rawValue)
    }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:3) {
                    Text(filename).font(.nativeHeading).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 8) {
                        Text("Archived attachment")
                        if case .pdf(let pdf) = content, !pdf.isLocked {
                            NativePDFPagePicker(document: pdf, page: page, command: $pdfCommand)
                        }
                    }.font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
                Spacer()
                if let image = imagePreview.image, image.frameCount > 1 {
                    Button(paused ? "Play" : "Pause") { paused.toggle() }
                        .accessibilityLabel(paused ? "Play animated image" : "Pause animated image")
                        .keyboardShortcut(.space,modifiers:[])
                }
                if case .text = content {
                    Toggle("Wrap lines",isOn:$wrap).toggleStyle(.checkbox)
                    Button { findRequest += 1 } label:{ Image(systemName:"magnifyingglass") }.accessibilityLabel("Find in archived document").keyboardShortcut("f",modifiers:.command)
                }
                if case .pdf(let pdf) = content,!pdf.isLocked {
                    NativePDFControls(document: pdf, command: $pdfCommand, page: page, findRequest: $findRequest, archived: true)
                }
                if model.isArchiveImage(current, archive: archive) || documentKind == .pdf {
                    Button {
                        model.originalWindow(for: .archive(kind, name, archive, current), style: style, initialPage: page)?.showWindow(nil)
                    } label: { Image(systemName: "macwindow.badge.plus") }
                    .accessibilityLabel(documentKind == .pdf ? "Open PDF in new window" : "Open original in new window")
                    .help(documentKind == .pdf ? "Open PDF in new window" : "Open original in new window")
                    .keyboardShortcut("o", modifiers: .command)
                }
                Button("Show message") {
                    guard canShowMessage else { return }
                    retireContent()
                    showMessage(current)
                }
                .keyboardShortcut("j",modifiers:[.command,.shift])
                .disabled(!canShowMessage)
                Button { close() } label:{ Image(systemName:"xmark") }.accessibilityLabel("Close archived attachment").keyboardShortcut(searchingPDF ? nil : .cancelAction)
            }.buttonStyle(NativeToolbarButtonStyle()).padding(16)
            Divider()
            ZStack {
                NativeChatColors.canvas
                if model.isArchiveImage(current, archive: archive) {
                    NativeImageZoomView(currentImage:{ imagePreview.image?.image },label:filename,
                        playing:(imagePreview.image?.frameCount ?? 0) > 1 && applicationActive && !paused,canvas:NativeChatColors.canvas,
                        sourceDimensions: current.file_props?.image, didFinishPlayback:{ paused = true },
                        zoomOutLabel:"Zoom out archived image",zoomInLabel:"Zoom in archived image",
                        previousImage: position.flatMap { canMove(.older, at: $0) ? { move(.older) } : nil },
                        nextImage: position.flatMap { canMove(.newer, at: $0) ? { move(.newer) } : nil }) {
                        unavailableAttachment
                    } status: {
                        if let display = imagePreview.image {
                            Text(display.isFallbackPreview ? "Preview image" : "Original image")
                                .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                        }
                    }.id(current.id)
                } else if let content { preview(content) }
                else { unavailableAttachment }
            }
            Divider()
            if pagingTask != nil {
                HStack {
                    ProgressView("Finding more images…").controlSize(.small)
                    Button("Cancel") { cancelPaging() }
                }.padding(8)
            } else if let retryDirection {
                Button("Try loading images again") { move(retryDirection) }.disabled(saving).padding(8)
            }
            if model.isArchiveImage(current, archive: archive), !model.archiveMessageText(current, archive: archive).isEmpty {
                NativeGalleryCaption {
                    VStack(alignment: .leading, spacing: 3) {
                        NativeArchiveMessageText(text: model.archiveMessageText(current, archive: archive), model: model)
                            .modifier(NativeArchiveLinkOpening(post: current, archive: archive, model: model))
                    }
                }.id(current.id)
            }
            HStack(spacing:12) {
                if let position {
                    Button { move(.older) } label:{ Image(systemName:"chevron.left") }.accessibilityLabel("Previous archived image").disabled(!canMove(.older,at:position)).keyboardShortcut(.leftArrow,modifiers:[])
                    Button { move(.newer) } label:{ Image(systemName:"chevron.right") }.accessibilityLabel("Next archived image").disabled(!canMove(.newer,at:position)).keyboardShortcut(.rightArrow,modifiers:[])
                    let positionLabel: LocalizedStringKey = images.count == 1
                        ? "1 image loaded"
                        : "\(position + 1) of \(images.count) loaded images"
                    Text(positionLabel).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
                if let saved { Text(saved).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                if let saveFailure { Text(saveFailure).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                Spacer()
                if saving { ProgressView().controlSize(.small);Button("Cancel save") { NativeCancelSaveClick.perform { saveTask?.cancel();panel?.cancel(nil) } } }
                else {
                    Button("Save original") { save(open:false) }
                    Button("Save & open") { save(open:true) }
                }
            }.buttonStyle(NativeToolbarButtonStyle()).padding(16)
        }.modifier(NativeAttachmentSheetSizing.archive).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .onAppear { session = model.accountGeneration;applicationActive = NSApp.isActive;load() }
            .onDisappear { retireContent() }
            .onChange(of:reduceMotion) { paused = $0 }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in applicationActive = true }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in applicationActive = false }
            .onChange(of:model.archiveContentEpoch) { _ in if archive.props.channel.encrypted { close() } }
            .onChange(of:model.accountGeneration) { if $0 != session { close() } }
            .onChange(of:model.connected) { if !$0 { close() } }
    }
    @ViewBuilder private var unavailableAttachment: some View {
        if loading {
            ProgressView("Loading archived attachment…").allowsHitTesting(false)
        } else if let failure {
            VStack(spacing: 14) {
                Text(failure).multilineTextAlignment(.center).allowsHitTesting(false)
                Button("Try again") { load(retrying: true) }
            }.padding(30)
        } else {
            Text("Save this attachment to open it in its default app.")
        }
    }

    private var canShowMessage: Bool {
        !saving && session == model.accountGeneration && model.canOpenArchiveAttachment(current,archive:archive)
    }

    @ViewBuilder private func preview(_ value:NativeDocumentContent)->some View {
        switch value {
        case .quickLook(let document): NativeOfficePreviewView(document:document).id(ObjectIdentifier(document))
        case .text(let text):
            if current.file_props?.is_snippet == true { NativeCodeEditor(text:.constant(text),filename:filename,editable:false,wrap:wrap,findRequest:findRequest,label:"Archived document text",searching:$searchingPDF) }
            else { NativeTextDocumentView(text:text,wrap:wrap,findRequest:findRequest,searching:$searchingPDF) }
        case .media(let media):NativeMediaPlayerView(playback:media,retry:{ load(retrying: true) })
        case .pdf(let pdf):
            if pdf.isLocked {
                VStack(spacing:14) {
                    Text("This PDF needs a password.").font(.nativeHeading)
                    SecureField("PDF password",text:$password).frame(width:280).textFieldStyle(.nativeDialog).onSubmit { unlock(pdf) }
                    if unlockFailure { Text("The password did not unlock this PDF.").foregroundColor(NativeChatColors.warning) }
                    Button("Unlock PDF") { unlock(pdf) }
                }.id(pdfRevision)
            } else {
                NativeSearchablePDF(document:pdf,command:pdfCommand,page:$page,findRequest:findRequest,searching:$searchingPDF,openLink:{ url in
                    guard model.accountGeneration == session,model.canReadArchive(archive) else { return };NativePDFLinks.open(url)
                }).id(ObjectIdentifier(pdf))
            }
        }
    }
    private func close() {
        retireContent()
        dismiss()
    }
    private func retireContent() {
        mediaRetryState = nil
        cancelPaging()
        request = UUID();previewTask?.cancel();panel?.cancel(nil)
        // A running save goes on without this window, as in the other viewers. The model says how it ended.
        if !transferring { saveTask?.cancel() }
        content?.dispose();content = nil;imagePreview.image = nil;password = "";saved = nil;failure = nil;saveFailure = nil;loading = false
    }
    private func unlock(_ pdf:PDFDocument) { unlockFailure = !pdf.unlock(withPassword:password);password = "";pdfRevision += 1 }
    private func cancelPaging() {
        pagingTask?.cancel()
        pagingTask = nil
        retryDirection = nil
    }
    private func move(_ direction: ChatArchivePageDirection) {
        guard let position, canMove(direction,at:position) else { return }
        if needsPage(direction,at:position) {
            retryDirection = nil
            let fromRoot = direction == .newer && current.id == rootID && hasOlder
            let fallback = direction == .older ? images.first(where:{ $0.id == rootID }) : nil
            pagingTask = Task { @MainActor in
                defer { if !Task.isCancelled { pagingTask = nil } }
                do {
                    let adjacent = try await loadPage(direction,fromRoot)
                    try Task.checkCancellation()
                    if let selected = adjacent ?? fallback { current = selected;load() }
                } catch is CancellationError { }
                catch { if !Task.isCancelled { retryDirection = direction } }
            }
        } else {
            cancelPaging()
            current = images[position + direction.rawValue]
            load()
        }
    }
    private func load(retrying: Bool = false) {
        if !retrying { mediaRetryState = nil }
        else if case .media(let playback) = content { mediaRetryState = playback.retryState }
        previewTask?.cancel();request = UUID();let id = request,post = current,epoch = model.archiveContentEpoch(of:archive)
        paused = reduceMotion
        content?.dispose();content = nil;imagePreview.image = nil;failure = nil;saved = nil;saveFailure = nil;page = 1;password = "";unlockFailure = false;pdfCommand = .init()
        let imageFile = model.isArchiveImage(post,archive:archive),kindOfDocument = documentKind
        guard model.canOpenArchiveAttachment(post,archive:archive) else { loading = false;return }
        guard imageFile || kindOfDocument != nil else { loading = false;return }
        loading = true
        previewTask = Task { @MainActor in
            defer { if request == id { loading = false } }
            do {
                let bytes = try await model.archivedAttachmentPreview(kind:kind,name:name,archive:archive,post:post,maximumBytes:imageFile ? 32 * 1024 * 1024 : kindOfDocument!.limit,expectedAccount:session)
                try Task.checkCancellation();guard request == id,model.accountGeneration == session,model.archiveContentEpoch(of:archive) == epoch,model.canReadArchive(archive) else { return }
                if imageFile {
                    guard let decoded = try await NativeViewerImage.load(bytes,original:true) else {
                        throw ChatAPIError.invalidResponse
                    }
                    guard !Task.isCancelled,request == id,model.accountGeneration == session,
                          model.archiveContentEpoch(of:archive) == epoch,model.canReadArchive(archive) else { return }
                    imagePreview.image = decoded
                } else if let kindOfDocument {
                    let filename = NativeDocumentKind.previewFilename(model.archiveFilename(post, archive: archive), file: post.file_props)
                    let decoded = try await NativeDocumentContent.load(bytes,kind:kindOfDocument,filename:filename,isSnippet:post.file_props?.is_snippet == true)
                    guard !Task.isCancelled,request == id,model.accountGeneration == session,model.archiveContentEpoch(of:archive) == epoch,model.canReadArchive(archive) else { decoded.dispose();return }
                    if case .media(let media) = decoded {
                        // The controls of a recording in the conversation are behind this window.
                        media.onPlay = { [weak model] in model?.pauseRecordings() }
                        if let mediaRetryState { media.restore(mediaRetryState) }
                    }
                    content = decoded
                }
            } catch is CancellationError { }
            catch { if request == id { failure = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not preview this archived attachment. Retry or save the original.") } }
        }
    }
    private func save(open:Bool) {
        guard !saving,model.canOpenArchiveAttachment(current,archive:archive) else { return };cancelPaging();saving = true;saved = nil;saveFailure = nil
        let post = current,expected = session,epoch = model.archiveContentEpoch(of:archive)
        saveTask = Task { @MainActor in
            defer { saving = false;transferring = false;panel = nil;saveTask = nil }
            let filename = model.archiveFilename(post, archive: archive)
            let proposed = await model.suggestedDownloadDestination(filename: filename)
            guard !Task.isCancelled, model.accountGeneration == expected, model.archiveContentEpoch(of:archive) == epoch,
                  current.id == post.id, model.canOpenArchiveAttachment(post, archive: archive) else { return }
            var destination:URL? = proposed
            let asks = model.downloadPreferences.asksWhereToSave
            if asks {
                let chooser = NSSavePanel()
                panel = chooser
                chooser.title = open ? "Save and open archived attachment" : "Save archived attachment"
                chooser.directoryURL = proposed.deletingLastPathComponent()
                chooser.nameFieldStringValue = proposed.lastPathComponent
                let accepted = await withCheckedContinuation { continuation in chooser.begin { continuation.resume(returning:$0 == .OK) } }
                destination = accepted ? chooser.url : nil
            }
            do {
                try Task.checkCancellation();guard let url = destination,model.accountGeneration == expected,model.archiveContentEpoch(of:archive) == epoch,model.canReadArchive(archive) else { return }
                transferring = true
                let file = try await model.saveArchivedAttachment(kind:kind,name:name,archive:archive,post:post,to:url,chosen:asks,expectedAccount:expected)
                try Task.checkCancellation();guard model.accountGeneration == expected,model.archiveContentEpoch(of:archive) == epoch,model.canReadArchive(archive) else { return }
                saved = "Saved " + file.lastPathComponent
                let note = { @MainActor () -> Void in
                    guard !asks, let record = model.downloadHistory.first(where: { $0.postID == post.id && $0.state == .saved && $0.destination == file }) else { return }
                    model.noteSavedDownload(record.id, at: file)
                }
                if open { await model.openSavedAttachment(at: file, postID: post.id, expectedAccount: expected, declined: note) } else { note() }
            } catch is CancellationError { }
            catch { saveFailure = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not save the archived attachment. Refresh the archive and try again.") }
        }
    }
}
