import AppKit
import SwiftUI

/// A picture in an archived message. When it cannot be loaded, only the file button beside it remains.
struct NativeArchivedPicture: View {
    let post: ChatPost
    let archive: ChatArchive
    @ObservedObject var model: NativeChatPreviewModel
    let open: () -> Void
    @State private var loaded: (source: NativeChatPreviewModel.ArchiveThumbnailRequest.Source, image: NSImage)?
    @State private var failed: NativeChatPreviewModel.ArchiveThumbnailRequest?

    var body: some View {
        if let request = model.archiveThumbnailRequest(post, archive: archive), failed != request {
            let image = loaded.flatMap { $0.source == request.source ? $0.image : nil }
            let name = model.archiveFilename(post, archive: archive)
            Button(action: open) {
                MessageThumbnailLayout(metadata: post.file_props?.image, decodedSize: image?.size) {
                    if let image { NativeInlineImageView(image: image, label: "Image attachment: " + name).clipShape(RoundedRectangle(cornerRadius: 8)) }
                    else { Image(systemName: "photo").foregroundColor(NativeChatColors.muted) }
                }.clipped().contentShape(Rectangle())
            }.buttonStyle(.plain).help("Open image").accessibilityLabel("View image: " + name)
                .task(id: request) {
                    guard loaded?.source != request.source else { return }
                    let image = await model.archiveThumbnail(post, archive: archive)
                    guard !Task.isCancelled, model.archiveThumbnailRequest(post, archive: archive) == request else { return }
                    if let image { loaded = (request.source, image) } else { failed = request }
                }
        }
    }
}
