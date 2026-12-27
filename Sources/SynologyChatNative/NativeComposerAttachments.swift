import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

enum NativeComposerAttachmentInput {
    case none, files([URL]), image(Data, String), items([NativeComposerAttachmentItem]), promised(NativePromisedFiles), invalid(String)
}

enum NativeComposerAttachmentItem: Sendable {
    case file(URL), image(Data, String), text(String, filename: String)
}

/// The files that this app wrote for a review. Only this record makes a file ours: its name
/// goes to the server and could belong to any file of the person.
final class NativeGeneratedFiles: @unchecked Sendable {
    enum Kind { case picture, screenshot, text, promised }
    static let shared = NativeGeneratedFiles()
    private let lock = NSLock()
    private var kinds: [URL: Kind] = [:]
    func record(_ file: URL, _ kind: Kind) { lock.lock(); defer { lock.unlock() }; kinds[file] = kind }
    func kind(of file: URL) -> Kind? { lock.lock(); defer { lock.unlock() }; return kinds[file] }
    func forget(_ file: URL) -> Bool { lock.lock(); defer { lock.unlock() }; return kinds.removeValue(forKey: file) != nil }
}

enum NativeComposerAttachmentReader {
    static let maximumImageBytes = 128 * 1024 * 1024
    static let imageTypes:[(NSPasteboard.PasteboardType,String)] = [(.png,"png"),(.init("public.jpeg"),"jpg"),(.init("com.compuserve.gif"),"gif"),(.tiff,"tiff")]
    static let promiseTypes:[NSPasteboard.PasteboardType] = [.init("com.apple.pasteboard.promised-file-content-type"),.init("com.apple.pasteboard.promised-file-url"),.init("Apple files promise pasteboard type"),.init("NSFilesPromisePboardType")]
    static var types:[NSPasteboard.PasteboardType] { [.fileURL] + imageTypes.map(\.0) + promiseTypes + NativePromisedFiles.types.filter { !promiseTypes.contains($0) } }
    static func hasAttachment(_ pasteboard:NSPasteboard) -> Bool { pasteboard.availableType(from:types) != nil }

    enum PasteContent { case standard, attachment, richTextWithImage }

    static func pasteContent(_ pasteboard: NSPasteboard) -> PasteContent {
        guard hasAttachment(pasteboard) else { return .standard }
        // Synology's macOS client gives RTF precedence over the image of a copied selection.
        guard pasteboard.availableType(from: [.rtf]) != nil, pasteboard.pasteboardItems?.count == 1,
              pasteboard.availableType(from: [.fileURL] + promiseTypes) == nil else { return .attachment }
        return .richTextWithImage
    }
    /// Called only for an explicit paste/drop, never as a background clipboard monitor.
    static func read(_ pasteboard:NSPasteboard) -> NativeComposerAttachmentInput {
        guard hasAttachment(pasteboard) else { return .none }
        do {
            guard let items = pasteboard.pasteboardItems, !items.isEmpty else { throw ChatAPIError.invalidResponse }
            try ChatAttachmentSelection.validateCount(inputCount: items.count, additionCount: 0)
            var imageBytes = 0
            let selection = try items.map { item -> NativeComposerAttachmentItem in
                // A saved image often also advertises raster data. Keep the
                // original file and never stage both representations.
                if item.types.contains(.fileURL) {
                    guard let data = item.data(forType: .fileURL) else { throw ChatAPIError.invalidResponse }
                    return .file(try ChatAttachmentSelection.localReference(data))
                }
                guard let (type, format) = imageTypes.first(where: { item.types.contains($0.0) }),
                      let data = item.data(forType: type), !data.isEmpty,
                      data.count <= maximumImageBytes - imageBytes else {
                    throw ChatTransferError(interfaceKey: "Every pasted item must be a saved local file or supported image. Clipboard images must total at most 128 MB. No files were added.")
                }
                imageBytes += data.count
                return .image(data, format)
            }
            let files = selection.compactMap { item -> URL? in if case .file(let file) = item { return file }; return nil }
            if files.count == selection.count { return .files(try ChatAttachmentSelection.localFiles(files)) }
            if selection.count == 1, case .image(let data, let format) = selection[0] { return .image(data, format) }
            return .items(selection)
        } catch { return .invalid((error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not read this selection. Save the items locally and attach them instead.")) }
    }
    /// Prepare the complete ordered selection before handing ownership to a
    /// review. Failed/cancelled batches delete only files created by this read.
    static func prepare(_ items: [NativeComposerAttachmentItem], date: Date = Date()) throws -> NativeConversationDropAttachments {
        try ChatAttachmentSelection.validateCount(inputCount: items.count, additionCount: 0)
        guard !items.isEmpty else { throw ChatAPIError.invalidResponse }
        var files: [URL] = [], generated: Set<URL> = [], imageBytes = 0, pictures = 0
        do {
            for item in items {
                try Task.checkCancellation()
                switch item {
                case .file(let file):
                    _ = try ChatAttachmentSelection.localReference(Data(file.absoluteString.utf8))
                    files.append(file)
                case .text(let text, let filename):
                    let file = try writePasteFile(Data(text.utf8), filename: filename, kind: .text)
                    generated.insert(file); files.append(file)
                case .image(let data, let format):
                    guard !data.isEmpty, data.count <= maximumImageBytes - imageBytes else {
                        throw ChatTransferError(interfaceKey: "Clipboard images must total at most 128 MB. No files were added.")
                    }
                    imageBytes += data.count
                    pictures += 1
                    let file = try writeImage(data, format: format, date: date, number: pictures)
                    generated.insert(file); files.append(file)
                }
            }
            let complete = try ChatAttachmentSelection.localFiles(files)
            let selection = ChatAttachmentSelection.withoutFolders(complete)
            try ChatAttachmentSelection.requireAvailable(selection.files)
            try Task.checkCancellation()
            return .init(files: selection.files, generatedFiles: generated, skippedFolders: selection.folders)
        } catch {
            for file in generated { removeGeneratedFile(file) }
            throw error
        }
    }
    /// Dated, so that saved files and file lists can be told apart. Several pictures of one paste are numbered.
    static func pictureName(_ kind:NativeGeneratedFiles.Kind,date:Date,number:Int = 1) -> String {
        (kind == .screenshot ? "Pasted Screenshot " : "Pasted Image ") + NativePastedSnippet.timestamp(date) + (number > 1 ? " \(number)" : "")
    }
    static func writeImage(_ data:Data,format:String,kind:NativeGeneratedFiles.Kind = .picture,date:Date = Date(),number:Int = 1) throws -> URL {
        try Task.checkCancellation()
        guard data.count <= maximumImageBytes,let source = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0,height > 0,width <= 16000,height <= 16000,width <= 32000000 / height else {
            throw ChatTransferError(interfaceKey:"Could not prepare this image. Save it as a file and attach it instead.")
        }
        let expected:[String:String] = ["png":UTType.png.identifier,"jpg":UTType.jpeg.identifier,"gif":UTType.gif.identifier,"tiff":UTType.tiff.identifier]
        guard expected[format] == type else { throw ChatTransferError(interfaceKey:"The clipboard image format is not supported.") }
        if kind == .screenshot,NativeImagePreview.decode(data) == nil {throw ChatTransferError(interfaceKey:"Could not read the captured image. Capture it again before sending.")}
        let output:Data
        let ext:String
        if format == "tiff" {
            guard let image = CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:max(width,height),kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else { throw ChatAPIError.invalidResponse }
            let encoded = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(encoded,UTType.png.identifier as CFString,1,nil) else { throw ChatAPIError.invalidResponse }
            CGImageDestinationAddImage(destination,image,nil)
            guard CGImageDestinationFinalize(destination) else { throw ChatAPIError.invalidResponse }
            output = encoded as Data;ext = "png"
        } else { output = data;ext = format }
        return try writePasteFile(output, filename: pictureName(kind,date:date,number:number)+"."+ext, kind: kind)
    }
    private static func writePasteFile(_ data: Data, filename: String, kind: NativeGeneratedFiles.Kind) throws -> URL {
        try Task.checkCancellation()
        guard ChatMultipartBody.safeFilename(filename) == filename, filename != ".", filename != ".." else { throw ChatAPIError.invalidResponse }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-chat-paste-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let file = folder.appendingPathComponent(filename)
        do {
            guard FileManager.default.createFile(atPath:file.path,contents:data,attributes:[.posixPermissions:0o600]) else { throw ChatAPIError.invalidResponse }
            try Task.checkCancellation();NativeGeneratedFiles.shared.record(file,kind);return file
        } catch { try? FileManager.default.removeItem(at:folder);throw error }
    }
    static func removeGeneratedFile(_ file:URL) {
        let folder = file.deletingLastPathComponent()
        guard NativeGeneratedFiles.shared.forget(file) else { return }
        // A user can save another file beside the generated image. Remove only our file and an empty folder.
        unlink(file.path)
        rmdir(folder.path)
    }
}
