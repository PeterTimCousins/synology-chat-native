import AppKit
import SwiftUI

struct NativeAttachmentItem: Identifiable {
    enum State: Equatable { case queued, sending, sent(Int64), unconfirmed(String), blocked(String) }
    let id = UUID()
    enum Source {case local(URL),nas(ChatNASFile)}
    /// Found in the review, so that the other files can be sent without this one.
    enum Issue: Equatable {
        case empty, overLimit(Int64), overEncryptedLimit
        var message:String {
            func size(_ bytes:Int64) -> String { ByteCountFormatter.string(fromByteCount:bytes,countStyle:.memory) }
            switch self {
            case .empty: return NativeLocalizedStrings.text("This file is empty, so it can’t be sent.")
            case .overLimit(let limit): return NativeLocalizedStrings.object("This file is larger than the server allows (%@).",size(limit))
            case .overEncryptedLimit: return NativeLocalizedStrings.object("Files in encrypted conversations can be up to %@.",size(ChatMultipartBody.encryptedFileLimit))
            }
        }
    }
    fileprivate(set) var source:Source
    init(file:URL,caption:String) {source = .local(file);self.caption = caption}
    init(nasFile:ChatNASFile,caption:String) {source = .nas(nasFile);self.caption = caption}
    var localFile:URL? {if case .local(let file) = source {return file};return nil}
    var nasFile:ChatNASFile? {if case .nas(let file) = source {return file};return nil}
    var displayName:String {localFile?.lastPathComponent ?? nasFile?.name ?? "File"}
    var sourceID:String {localFile.map {"local:"+$0.standardizedFileURL.absoluteString} ?? "nas:"+(nasFile?.path ?? "")}
    var size:Int64? {
        if let file = nasFile { return file.additional.size }
        guard var file = localFile else { return nil }
        file.removeAllCachedResourceValues()
        return (try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize).map(Int64.init)
    }
    var caption: String
    var state = State.queued
    /// Why the server refused this file. It was not posted, so it can be sent again.
    var refusal: String?
    fileprivate(set) var issue: Issue?
    fileprivate var isReady: Bool { state == .queued && issue == nil }
    fileprivate var isSent: Bool { if case .sent = state { return true };return false }

    fileprivate func currentIssue(limit:Int64?,encrypted:Bool) -> Issue? {
        // The server checks NAS files itself, and each one is read again before it is sent.
        guard localFile != nil,let size else { return nil }
        if size == 0 { return .empty }
        if encrypted,size > ChatMultipartBody.encryptedFileLimit { return .overEncryptedLimit }
        guard let limit,limit > 0,size > max(0,limit - (encrypted ? ChatMultipartBody.encryptionOverhead : 0)) else { return nil }
        return .overLimit(limit)
    }
}

/// One deliberate send per queued file. Failed/ambiguous deliveries are never silently retried.
@MainActor final class NativeAttachmentBatch: ObservableObject, Identifiable {
    let id = UUID()
    let channelID:Int64
    let channelTitle:String
    let rootID:Int64?
    let encrypted:Bool
    let keyEnvelope:String?
    let originalCaption:String
    private(set) var originalCaptionItemID:UUID?
    /// The person sent that file, or chose one caption for all, after clearing its caption. Text given to it later
    /// is not a changed copy of the composer's.
    private var originalCaptionWasCleared = false
    private func noteClearedOriginalCaption() {
        if items.contains(where:{ $0.id == originalCaptionItemID && Self.isBlank($0.caption) }) { originalCaptionWasCleared = true }
    }
    /// This file has the composer's text, or a changed copy of it.
    func replacesOriginalCaption(_ item:NativeAttachmentItem) -> Bool { item.id == originalCaptionItemID && !originalCaptionWasCleared }
    @Published private(set) var items:[NativeAttachmentItem] = []
    @Published private(set) var sending = false
    @Published var validationError:String?
    /// Folders left out of the last selection that added files.
    @Published var skippedFolders:[URL] = []
    /// Files that the next Send includes.
    var queuedCount:Int { items.filter(\.isReady).count }
    var issueCount:Int { items.filter { $0.issue != nil && $0.state == .queued }.count }
    /// Files that certainly did not reach the server.
    var unsentCount:Int { items.filter { item in
        switch item.state { case .queued,.blocked: return true;case .sending,.sent,.unconfirmed: return false }
    }.count }
    /// The server's limit in bytes, once known. Zero means that it has none.
    var sizeLimit:Int64? { didSet { if sizeLimit != oldValue { checkFiles() } } }
    /// Set once the files have been handed over for sending. They are then kept until the person decides.
    var hasLeftReview = false
    /// Who holds the text. The composer keeps the text that opened the review until the files that carry it are sent,
    /// or until files that hold a changed copy of it are let go. Everything else written here belongs to the files.
    /// Whenever files are let go, `heldTexts` returns to the composer, in the model's `release` and `removeAttachment` only.
    private(set) var draftIsInComposer = true
    /// The composer text that left with these files. It returns there if they are never sent.
    var takenDraft:String?
    func takeDraft() { takenDraft = originalCaption;draftIsInComposer = false }
    /// That text may already have been sent as a message. The doubt returns to the composer with it.
    var takenAttempt:NativeDeliveryChecks.Attempt?
    /// Text that is nowhere else: not confirmed as sent, and not in the composer.
    var heldTexts:[String] {
        let sent = items.filter(\.isSent).map(\.caption)
        var texts = items.filter { !$0.isSent }.map(outgoingCaption)
        if !sharesCaption,sharedCaptionWasTyped { texts.append(sharedCaption) }
        if let takenDraft,!draftHasCarrier { texts.insert(takenDraft,at:0) }
        var held:[String] = []
        for text in texts where !Self.isBlank(text) && !sent.contains(text) && !held.contains(text) {
            if takenDraft == nil,draftIsInComposer,text.utf8.elementsEqual(originalCaption.utf8) { continue }
            held.append(text)
        }
        return held
    }
    var writtenText:String? { let texts = heldTexts;return texts.isEmpty ? nil : texts.joined(separator:"\n") }
    private static func isBlank(_ text:String) -> Bool { text.allSatisfy(\.isWhitespace) }
    /// Some file that has not been confirmed has the text of the composer.
    var draftHasCarrier:Bool { items.contains { !$0.isSent && carriesOriginalCaption($0) } }
    let nasPictures = NativeNASPictures()
    var nextSendCarriesOriginalCaption:Bool { items.contains { $0.isReady && carriesOriginalCaption($0) } }
    var sentCount:Int { items.filter { if case .sent = $0.state { return true };return false }.count }
    var unconfirmedCount:Int { items.filter { if case .unconfirmed = $0.state { return true };return false }.count }
    var finished:Bool { !items.isEmpty && sentCount == items.count }
    var canSend:Bool { !sending && queuedCount > 0 && (sharesCaption ? ChatMessageText.isAllowed(sharedCaption) : items.filter(\.isReady).allSatisfy { ChatMessageText.isAllowed($0.caption) }) }
    /// One caption can stand in for the separate ones on every file still to be sent.
    @Published private(set) var sharesCaption = false
    @Published private(set) var sharedCaption = ""
    /// It is kept while the separate captions are shown again, although no file has it then.
    private var sharedCaptionWasTyped = false
    var canShareCaption:Bool { queuedCount > 1 }
    func setSharesCaption(_ shares:Bool) {
        guard !sending,shares != sharesCaption,!shares || canShareCaption else { return }
        if shares { noteClearedOriginalCaption() }
        if shares,sharedCaption.isEmpty { sharedCaption = items.first { $0.state == .queued && !$0.caption.isEmpty }?.caption ?? "" }
        sharesCaption = shares
        if !shares,items.contains(where:{ $0.caption == sharedCaption }) { sharedCaptionWasTyped = false }
    }
    func setSharedCaption(_ text:String) {
        guard !sending,sharesCaption else { return }
        if text != sharedCaption { sharedCaptionWasTyped = true }
        sharedCaption = text
    }
    /// The shared caption replaces the separate ones only as the files are sent.
    private func outgoingCaption(_ item:NativeAttachmentItem) -> String {
        sharesCaption && item.state == .queued ? sharedCaption : item.caption
    }
    /// Sending this file also sends the message draft that opened the review. A file whose caption was cleared does not.
    func carriesOriginalCaption(_ item:NativeAttachmentItem) -> Bool {
        let caption = outgoingCaption(item)
        return !Self.isBlank(caption) && (replacesOriginalCaption(item) || caption.utf8.elementsEqual(originalCaption.utf8))
    }
    init(files:[URL],caption:String,channelID:Int64,channelTitle:String,rootID:Int64?,encrypted:Bool,keyEnvelope:String?) {
        self.channelID = channelID;self.channelTitle = channelTitle;self.rootID = rootID
        self.encrypted = encrypted;self.keyEnvelope = keyEnvelope;self.originalCaption = caption
        append(files)
        if !items.isEmpty { items[0].caption = caption;originalCaptionItemID = items[0].id }
    }
    func refreshFileMetadata() { checkFiles() }
    /// Sizes are read here only, because the review asks for the result many times.
    private func checkFiles() {
        guard !sending else { return }
        items = items.map { var item = $0;item.issue = item.currentIssue(limit:sizeLimit,encrypted:encrypted);return item }
    }
    /// A file that was sent, or may have been, can be added again on purpose.
    private func isWaiting(_ item:NativeAttachmentItem) -> Bool {
        switch item.state { case .queued,.blocked,.sending: return true;case .sent,.unconfirmed: return false }
    }
    /// The reason may be gone, such as a full disk or a drive that was away. The person can edit and send these files again.
    func readyBlockedFiles() {
        guard !sending else { return }
        for index in items.indices { if case .blocked(let reason) = items[index].state { items[index].state = .queued;items[index].refusal = reason } }
        checkFiles()
    }
    @discardableResult func append(_ files:[URL]) -> Bool {
        guard !sending else { return false }
        do {
            let additions = try ChatAttachmentSelection.localFiles(files,existing:items.filter(isWaiting).compactMap(\.localFile),existingCount:items.count)
            items += additions.map { NativeAttachmentItem(file:$0,caption:"") }
            checkFiles()
            validationError = nil;return true
        } catch { validationError = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not add these files. No files were added.");return false }
    }
    @discardableResult func appendNAS(_ files:[ChatNASFile]) -> Bool {
        guard !sending,!encrypted else {return false}
        do {
            try ChatAttachmentSelection.validateCount(inputCount:files.count,additionCount:0,existingCount:items.count)
            guard files.allSatisfy(\.selectable) else {throw ChatTransferError(interfaceKey:"Every selected NAS item must be an available readable file. No files were added.")}
            var known = Set(items.filter(isWaiting).compactMap { $0.nasFile?.path })
            let additions = files.filter {known.insert($0.path).inserted}
            try ChatAttachmentSelection.validateCount(inputCount:files.count,additionCount:additions.count,existingCount:items.count)
            items += additions.map {NativeAttachmentItem(nasFile:$0,caption:"")}
            if originalCaptionItemID == nil,let first = items.first {items[0].caption = originalCaption;originalCaptionItemID = first.id}
            validationError = nil;return true
        } catch {validationError = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not add these NAS files. No files were added.");return false}
    }
    func caption(_ id:UUID,text:String) {
        guard !sending,let index = items.firstIndex(where:{ $0.id == id }),items[index].state == .queued else { return }
        items[index].caption = text
    }
    func replaceQueuedFile(_ id: UUID, original: URL, with file: URL) -> Bool {
        guard !sending, let index = items.firstIndex(where: { $0.id == id && $0.localFile == original }),
              items[index].state == .queued else { return false }
        items[index].source = .local(file)
        checkFiles()
        return true
    }
    /// The composer's text stays with a file that has the same caption, so that it does not also return to the composer.
    private func passOnOriginalCaption(from item: NativeAttachmentItem) {
        let caption = outgoingCaption(item)
        guard item.id == originalCaptionItemID, !caption.isEmpty else { return }
        let others = items.filter { other in
            if case .sent = other.state { return false }
            return other.id != item.id && outgoingCaption(other).utf8.elementsEqual(caption.utf8)
        }
        if let next = others.first(where: \.isReady) ?? others.first(where: { $0.state == .queued }) ?? others.first { originalCaptionItemID = next.id }
    }
    @discardableResult func remove(_ id: UUID) -> NativeAttachmentItem? {
        guard !sending, let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        switch items[index].state {
        case .queued, .blocked:
            passOnOriginalCaption(from: items[index])
            let removed = items.remove(at: index)
            if sharesCaption, !canShareCaption {
                // The last file keeps the text that was about to be sent with it.
                if let last = items.firstIndex(where: \.isReady) ?? items.firstIndex(where: { $0.state == .queued }) { items[last].caption = sharedCaption }
                sharesCaption = false;sharedCaptionWasTyped = false
            }
            return removed
        case .sending, .sent, .unconfirmed: return nil
        }
    }
    enum RunOutcome { case ended,paused,halted }
    /// A file that is refused does not hold up the others. An unconfirmed one does, because the
    /// person has to check the conversation first. `resuming` continues one Send after a pause.
    @discardableResult func run(resuming:Bool = false,canContinue:() -> Bool,send:(NativeAttachmentItem) async throws -> ChatPost,received:(ChatPost,NativeAttachmentItem)->Void) async -> RunOutcome {
        checkFiles()
        guard canSend else { return .ended }
        sending = true;defer { sending = false }
        if sharesCaption { for index in items.indices where items[index].state == .queued { items[index].caption = sharedCaption } }
        noteClearedOriginalCaption()
        if !resuming { sharedCaptionWasTyped = false;for index in items.indices { items[index].refusal = nil } }
        // Nothing refused during this Send is tried again without another one.
        for index in items.indices where items[index].isReady && items[index].refusal == nil {
            guard !Task.isCancelled else { return .halted }
            guard canContinue() else { return .paused }
            let item = items[index]
            items[index].state = .sending
            do {
                let post = try await send(item)
                // A confirmed response can arrive as cancellation is requested. Preserve
                // its receipt; the owner separately checks account before publication.
                items[index].state = .sent(post.id)
                received(post,item)
            } catch is NativeUploadCutShort {
                items[index].state = .queued;return .halted
            } catch {
                let preflight = error as? ChatAttachmentPreflightFailure,nasPreflight = error as? ChatNASPreflightFailure
                if let message = preflight?.message ?? nasPreflight?.message {
                    if preflight?.concernsFile ?? nasPreflight?.concernsFile ?? true { items[index].state = .blocked(message);continue }
                    // The connection, the sign-in or the person stopped this one, so the others would stop too.
                    items[index].state = .queued;items[index].refusal = message;return .halted
                }
                if let refusal = error as? ChatAPIError,refusal.isDefiniteRefusal {
                    items[index].state = .queued;items[index].refusal = refusal.message()
                    if refusal.stopsFollowingFiles { return .halted }
                    continue
                }
                let detail = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Delivery could not be confirmed.")
                items[index].state = .unconfirmed(error is CancellationError
                    ? "Upload stopped. Check the conversation before attaching this file again."
                    : detail + " Check the conversation before attaching this file again.")
                return .halted
            }
        }
        return .ended
    }
}

struct NativeAttachmentBatchView:View {
    @ObservedObject var model:NativeChatPreviewModel
    @ObservedObject var batch:NativeAttachmentBatch
    var captureScreenshot: @Sendable () async throws -> Data? = NativeScreenshotCapture.capture
    @State private var showNASPicker = false
    @State private var pendingNASSelection:ChatNASSelection?
    @State private var cropTarget: NativeScreenshotCrop.Target?
    @State private var savingScreenshots:Set<UUID> = []
    @State private var screenshotSaveStatus:[UUID:String] = [:]
    private enum CaptionFocus:Equatable { case shared,item(UUID) }
    @State private var captionFocus:CaptionFocus?
    /// Escape belongs to the caption being edited, then to the Close button.
    private var editingCaption:Bool {
        guard !batch.sending,let captionFocus else { return false }
        switch captionFocus {
        case .shared: return batch.sharesCaption && batch.queuedCount > 0
        case .item(let id): return !batch.sharesCaption && batch.items.contains { $0.id == id && $0.state == .queued }
        }
    }
    private func focus(_ field:CaptionFocus) -> Binding<Bool> {
        Binding(get:{ captionFocus == field },set:{ if $0 { captionFocus = field } else if captionFocus == field { captionFocus = nil } })
    }
    private func focusFirstCaption() {
        captionFocus = batch.sharesCaption ? .shared : batch.items.first { $0.state == .queued }.map { .item($0.id) }
    }
    private func cancel() { if !batch.sending { model.dismissAttachmentBatch() } }
    private var canSend:Bool { batch.canSend && model.canInteract && model.selectedConversationIsWritable && !model.capturingScreenshot && !model.preparingComposerAttachment }
    private func send() {
        guard canSend,NativeComposerText.allowsComposerAction else { return }
        model.sendAttachmentBatch()
    }
    /// With a caption for each file, Return goes to the next one and sends from the last.
    private func continueCaption(after id:UUID) {
        let waiting = batch.items.filter { $0.state == .queued }
        guard let index = waiting.firstIndex(where:{ $0.id == id }) else { return }
        if index + 1 < waiting.count { captionFocus = .item(waiting[index + 1].id) } else { send() }
    }
    /// Files of a thread can be reviewed from its conversation, but new ones are added in the thread.
    private var isOpenHere:Bool { batch.rootID == nil || batch.rootID == model.threadRoot?.id }
    private var sharedCaption:some View {
        VStack(alignment:.leading,spacing:10) {
            Toggle("Use one caption for all files",isOn:Binding(get:{ batch.sharesCaption },set:{ batch.setSharesCaption($0);focusFirstCaption() }))
                .toggleStyle(.checkbox).disabled(batch.sending)
            if batch.sharesCaption {
                NativeCaptionField(model:model,channelID:batch.channelID,rootID:batch.rootID,text:Binding(get:{ batch.sharedCaption },set:{ batch.setSharedCaption($0) }),
                    focused:focus(.shared),placeholder:"Add a caption…",label:NativeLocalizedStrings.text("Caption for all files"),submit:send,cancel:cancel).disabled(batch.sending)
                NativeMessageLengthNotice(text:batch.sharedCaption)
            }
        }
    }
    private var singleImage:Bool {
        batch.items.count == 1 && batch.items.first?.localFile.map(NativeAttachmentImageLoader.supports) == true
    }
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:12) {
                VStack(alignment:.leading,spacing:3) {
                    Text("Send files").nativeDialogTitle()
                    Text(batch.channelTitle + (batch.rootID == nil ? "" : " · Thread reply")).font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                }
                Spacer()
                Button { model.dismissAttachmentBatch() } label: { Image(systemName:"xmark") }
                    .accessibilityLabel("Close attachment review").help(batch.hasLeftReview ? "Close and keep these files" : "Close attachment review").disabled(batch.sending).keyboardShortcut(editingCaption ? nil : .cancelAction)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            NativeWaitingNotificationNotice(model:model)
            if let message = batch.validationError {
                Label(message,systemImage:"exclamationmark.triangle")
                    .font(.nativeInterface).foregroundColor(NativeChatColors.warning).padding(.horizontal,20).padding(.bottom,16)
            }
            if !batch.skippedFolders.isEmpty {
                let names = batch.skippedFolders.map(\.lastPathComponent).joined(separator:", ")
                Label(NativeLocalizedStrings.object("Folders can’t be attached. Left out: %@",names),systemImage:"folder.badge.minus")
                    .font(.nativeInterface).foregroundColor(NativeChatColors.warning).lineLimit(2).help(names).padding(.horizontal,20).padding(.bottom,16)
            }
            if batch.issueCount > 0 {
                HStack(spacing:12) {
                    Label(NativeLocalizedStrings.count("%lld files can’t be sent because they are empty or too large.",Int64(batch.issueCount)),systemImage:"exclamationmark.triangle")
                        .font(.nativeInterface).foregroundColor(NativeChatColors.warning)
                    Spacer(minLength:0)
                    Button(batch.issueCount == 1 ? "Remove it" : "Remove them") { model.removeUnsendableAttachments(from:batch) }.disabled(batch.sending)
                }.padding(.horizontal,20).padding(.bottom,16)
            }
            if batch.unconfirmedCount > 0 {
                Label("Some deliveries need checking. Continue sends only files that have not been attempted.",systemImage:"exclamationmark.triangle")
                    .font(.nativeInterface).foregroundColor(NativeChatColors.warning).padding(.horizontal,20).padding(.bottom,16)
            }
            Divider().overlay(NativeChatColors.separator)
            ScrollViewReader { proxy in ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    if batch.items.isEmpty {
                        VStack(spacing:12) {
                            Image(systemName:"tray").font(.system(size:32,weight:.light)).foregroundColor(NativeChatColors.muted)
                            Text("No files attached").font(.system(size:16,weight:.semibold))
                            Text("Choose Add files to attach something to this conversation.")
                                .font(.nativeInterface).foregroundColor(NativeChatColors.muted).multilineTextAlignment(.center)
                        }.frame(maxWidth:.infinity).padding(.vertical,70)
                    }
                    if batch.canShareCaption || (batch.sharesCaption && batch.queuedCount > 0) { sharedCaption }
                    ForEach(batch.items) { item in
                        VStack(alignment:.leading,spacing:10) {
                            HStack(spacing:12) {
                                Image(systemName:NativeAttachmentImageLoader.supports(item.localFile ?? URL(fileURLWithPath:item.displayName)) ? "photo" : "doc.fill").font(.system(size:22)).foregroundColor(NativeChatColors.muted)
                                VStack(alignment:.leading,spacing:3) {
                                    Text(item.displayName).font(.nativeHeading).lineLimit(1).truncationMode(.middle)
                                    if let size = item.size {
                                        Text(ByteCountFormatter.string(fromByteCount:Int64(size),countStyle:.file)).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                    }
                                }
                                Spacer()
                                switch item.state {
                                case .queued,.blocked:
                                    Button { model.removeAttachment(item.id, from: batch) } label: { Image(systemName:"xmark") }
                                        .accessibilityLabel("Remove " + item.displayName).disabled(batch.sending)
                                case .sending: ProgressView().controlSize(.small)
                                case .sent: Label("Sent",systemImage:"checkmark.circle.fill").font(.nativeDetail).foregroundColor(NativeChatColors.success)
                                case .unconfirmed: Image(systemName:"exclamationmark.triangle").foregroundColor(NativeChatColors.warning)
                                }
                            }
                            if let file = item.localFile,NativeAttachmentImageLoader.supports(file),
                               !model.ownsScreenshot(file) {
                                NativeAttachmentImagePreview(file:file,maximumHeight:singleImage ? 280 : 180,onRefresh:batch.refreshFileMetadata)
                            }
                            if let file = item.localFile,model.ownsScreenshot(file) {
                                NativeScreenshotReviewImage(file:file).id(file)
                                    .onChange(of: file) { _ in screenshotSaveStatus[item.id] = nil }
                                HStack {
                                    if item.state == .queued,isOpenHere {
                                        Button("Crop screenshot…") {
                                            cropTarget = .init(id: item.id, file: file)
                                        }.disabled(batch.sending || model.preparingComposerAttachment || savingScreenshots.contains(item.id))
                                        Button("Retake screenshot…") {
                                            model.captureScreenshot(inThread: batch.rootID != nil, replacing: item.id, capture: captureScreenshot)
                                        }.disabled(batch.sending || model.preparingComposerAttachment || savingScreenshots.contains(item.id) || !model.canInteract)
                                    }
                                    Button("Save screenshot copy…") {
                                        savingScreenshots.insert(item.id);screenshotSaveStatus[item.id] = nil
                                        Task { @MainActor in
                                            defer {savingScreenshots.remove(item.id)}
                                            do {if try await model.saveScreenshotCopy(itemID:item.id) {screenshotSaveStatus[item.id] = "Copy saved"}}
                                            catch is CancellationError {} catch {screenshotSaveStatus[item.id] = "Could not save the screenshot copy. Choose another location."}
                                        }
                                    }.disabled(batch.sending || model.preparingComposerAttachment || savingScreenshots.contains(item.id))
                                    if let status = screenshotSaveStatus[item.id] {Text(status).font(.nativeDetail).foregroundColor(NativeChatColors.muted)}
                                }
                            }
                            if let file = item.nasFile {
                                NativeNASPicturePreview(model:model,batch:batch,file:file)
                                Text("From NAS").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                            }
                            if item.state == .queued,let issue = item.issue {Text(verbatim:issue.message).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true)}
                            if case .blocked(let reason) = item.state {Text(reason).font(.nativeDetail).foregroundColor(NativeChatColors.warning)}
                            if let refusal = item.refusal {Text(refusal).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true)}
                            if item.state == .queued {
                                if !batch.sharesCaption {
                                    NativeCaptionField(model:model,channelID:batch.channelID,rootID:batch.rootID,text:Binding(get:{ batch.items.first(where:{ $0.id == item.id })?.caption ?? "" },set:{ batch.caption(item.id,text:$0) }),
                                        focused:focus(.item(item.id)),placeholder:"Add a caption…",label:NativeLocalizedStrings.object("Caption for %@",item.displayName),submit:{ continueCaption(after:item.id) },cancel:cancel).disabled(batch.sending)
                                    NativeMessageLengthNotice(text:item.caption)
                                }
                            } else if !item.caption.isEmpty { NativeCaptionText(model:model,text:item.caption) }
                            if case .unconfirmed(let reason) = item.state { Text(reason).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                        }.padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                            .overlay(RoundedRectangle(cornerRadius:10).stroke(NativeChatColors.separator))
                    }
                }.padding(20)
            }.onChange(of:captionFocus) { focus in
                if case .item(let id)? = focus { proxy.scrollTo(id,anchor:.bottom) }
            } }
            Divider().overlay(NativeChatColors.separator)
            HStack(spacing:12) {
                Text(batch.sentCount == 0 && batch.unconfirmedCount == 0 ? "\(batch.items.count) " + (batch.items.count == 1 ? "file attached" : "files attached") : "\(batch.sentCount) of \(batch.items.count) sent").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                Spacer()
                if model.capturingScreenshot {
                    ProgressView().controlSize(.small)
                    Button("Cancel capture") { model.cancelScreenshotCapture() }
                } else if model.preparingComposerAttachment {
                    ProgressView().controlSize(.small)
                    Button("Cancel preparation") { model.cancelAttachmentPreparation() }
                } else {
                    if batch.hasLeftReview {
                        Button("Discard files") { model.discardAttachmentBatch() }.buttonStyle(NativeDialogButtonStyle())
                            .help("Removes these files from Chat. Unsent text returns to the message field.")
                    }
                    Button("Add files…") { Task { await model.chooseAttachment(inThread:batch.rootID != nil) } }
                        .buttonStyle(NativeDialogButtonStyle()).disabled(!model.canInteract || !isOpenHere)
                    if !batch.encrypted,model.canChooseNASFiles(inThread:batch.rootID != nil) {
                        Button("From NAS…") { showNASPicker = true }.buttonStyle(NativeDialogButtonStyle()).disabled(!isOpenHere)
                    }
                    Button(batch.items.isEmpty ? "Send files" : batch.sentCount == 0 && batch.unconfirmedCount == 0 ? "Send \(batch.queuedCount) " + (batch.queuedCount == 1 ? "file" : "files") : "Continue · \(batch.queuedCount) " + (batch.queuedCount == 1 ? "file" : "files")) {
                        send()
                    }.buttonStyle(NativeSendButtonStyle()).disabled(!canSend).keyboardShortcut(.return,modifiers:.command)
                }
            }.padding(20)
        }.frame(width:660,height:singleImage ? 600 : 560).background(NativeChatColors.canvas).foregroundColor(NativeChatColors.text)
            .tint(NativeChatColors.accent).nativeChatAppearance()
            .onAppear { focusFirstCaption() }
            .task(id:batch.items.count) { await model.readAttachmentLimit(for:batch) }
            .sheet(isPresented:$showNASPicker,onDismiss:{ if let pendingNASSelection { model.stageNASFiles(pendingNASSelection) };pendingNASSelection = nil }) {
                NativeNASFilePicker(model:model,inThread:batch.rootID != nil) { pendingNASSelection = $0 }
            }
            .sheet(item: $cropTarget) { target in
                NativeScreenshotCropView(file: target.file) { model.cropScreenshot(target, to: $0) }
            }
    }
}
