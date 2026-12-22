import AppKit
import ImageIO
import SwiftUI

/// Pictures chosen on the NAS, shown with the preview the server already keeps.
/// Read one at a time and only once each, so a long review stays light.
@MainActor final class NativeNASPictures: ObservableObject {
    static let maximumReads = 30
    @Published private(set) var images: [String: CGImage] = [:]
    private var requested: Set<String> = []
    private var last: Task<Void, Never>?

    func load(_ path: String, read: @escaping @MainActor () async -> CGImage?) async {
        guard requested.count < Self.maximumReads, requested.insert(path).inserted else { return }
        let previous = last
        let task = Task { [weak self] in
            await previous?.value
            guard let self, let image = await read() else { return }
            images[path] = image
        }
        last = task
        await task.value
    }

    nonisolated static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640, kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

struct NativeNASPicturePreview: View {
    let model: NativeChatPreviewModel
    let batch: NativeAttachmentBatch
    let file: ChatNASFile
    @ObservedObject private var pictures: NativeNASPictures

    init(model: NativeChatPreviewModel, batch: NativeAttachmentBatch, file: ChatNASFile) {
        self.model = model; self.batch = batch; self.file = file; pictures = batch.nasPictures
    }

    var body: some View {
        // The document icon above stays the only sign of a picture that cannot be read.
        Group {
            if let image = pictures.images[file.path] {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 180)
                    .background(NativeChatColors.canvas.opacity(0.65)).clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement().accessibilityAddTraits(.isImage)
                    .accessibilityLabel("Attachment preview: " + file.name)
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: file.path) {
            guard NativeAttachmentImageLoader.supports(URL(fileURLWithPath: file.path)) else { return }
            await pictures.load(file.path) { await model.nasPicture(file, for: batch) }
        }
    }
}
