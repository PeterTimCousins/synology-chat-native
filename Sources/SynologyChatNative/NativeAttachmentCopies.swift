import AppKit

/// Pictures for the clipboard.
extension NativeChatPreviewModel {
    func canCopyImage(_ post: ChatPost) -> Bool {
        post.file_props?.is_image == true && canSaveAttachment(post) && canReadImageSource(post)
            && (post.file_props?.size ?? 0) <= Int64(NativeViewerImage.maximumBytes)
    }

    func copyImage(_ post: ChatPost, to pasteboard: NSPasteboard = .general) async {
        guard canCopyImage(post) else { return }
        let account = accountGeneration, copy = UUID(), clipboard = pasteboard.changeCount
        imageCopy = (copy, post.id)
        defer { if imageCopy?.id == copy { imageCopy = nil } }
        do {
            let data = try await originalImageData(post)
            let formats = await Task.detached(priority: .userInitiated) { Self.clipboardFormats(data) }.value
            // Whatever was copied while this picture was loading is newer, and so is another picture chosen since.
            guard account == accountGeneration, canCopyImage(post), imageCopy?.id == copy, pasteboard.changeCount == clipboard else { return }
            guard !formats.isEmpty else { throw ChatAPIError.invalidResponse }
            let item = NSPasteboardItem()
            for (type, data) in formats { item.setData(data, forType: type) }
            pasteboard.clearContents(); pasteboard.writeObjects([item])
        } catch {
            guard account == accountGeneration else { return }
            self.error = NativeLocalizedStrings.text("Could not copy this image. Try again.")
        }
    }

    /// The original keeps its quality and movement. TIFF is what every Mac app can paste.
    nonisolated static func clipboardFormats(_ data: Data) -> [(NSPasteboard.PasteboardType, Data)] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let kind = CGImageSourceGetType(source) as String?,
              let image = NSBitmapImageRep(data: data) else { return [] }
        let original = NativeComposerAttachmentReader.imageTypes.map(\.0).first { $0.rawValue == kind && $0 != .tiff }
        let tiff = image.tiffRepresentation(using: .lzw, factor: 0)
        return [original.map { ($0, data) }, tiff.map { (.tiff, $0) }].compactMap { $0 }
    }

    /// What a deletion is about to remove, on a line or two.
    func deletionExcerpt(_ review: MessageDeletionReview) -> String {
        let text = NativeMessageCommands.excerpt(messageText(review.post), mentions: mentionNames)
        return text.isEmpty && review.post.type == "file" ? attachmentName(review.post) : text
    }
}
