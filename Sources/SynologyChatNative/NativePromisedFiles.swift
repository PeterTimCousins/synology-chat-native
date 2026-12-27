import AppKit

/// Files that another app, such as Mail or Photos, writes only once they have been dropped.
@MainActor final class NativePromisedFiles {
    static let types = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    static let timeout: UInt64 = 120_000_000_000
    private var folders: [URL] = []
    private let arrivals: AsyncStream<Result<URL, Error>>
    private let expected: Int

    /// Only for items that have neither a saved file nor a picture, because those can be read at once.
    static func areOffered(by pasteboard: NSPasteboard) -> Bool {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return false }
        return items.allSatisfy { item in
            types.contains { item.types.contains($0) }
                && !NativeConversationFileDropReader.attachmentTypes.contains { item.types.contains($0) }
        }
    }

    /// Must be called while the drop is taking place. The other app then starts to write.
    init?(_ pasteboard: NSPasteboard) {
        guard Self.areOffered(by: pasteboard),
              let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
              !receivers.isEmpty, receivers.count <= ChatAttachmentSelection.maximumFiles else { return nil }
        let (stream, arrived) = AsyncStream<Result<URL, Error>>.makeStream()
        let queue = OperationQueue()
        arrivals = stream
        expected = receivers.reduce(0) { $0 + max(1, $1.fileNames.count) }
        for receiver in receivers {
            // Two attachments can have the same name, so each has a folder of its own.
            let place = FileManager.default.temporaryDirectory.appendingPathComponent("native-chat-drop-" + UUID().uuidString)
            try? FileManager.default.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            folders.append(place)
            receiver.receivePromisedFiles(atDestination: place, options: [:], operationQueue: queue) { file, error in
                arrived.yield(error.map { .failure($0) } ?? .success(file))
            }
        }
        let limit = Self.timeout
        Task { try? await Task.sleep(nanoseconds: limit); arrived.finish() }
    }

    func attachments() async throws -> NativeConversationDropAttachments {
        var files: [URL] = []
        do {
            for await arrival in arrivals {
                files.append(try arrival.get())
                if files.count == expected { break }
            }
            try Task.checkCancellation()
            guard files.count == expected else { throw ChatTransferError(interfaceKey: "The dropped files took too long to load. Try again.") }
            // They can arrive in any order. Show them in the order in which they were selected.
            let order = folders.map(\.lastPathComponent)
            files.sort { order.firstIndex(of: $0.deletingLastPathComponent().lastPathComponent) ?? 0 < order.firstIndex(of: $1.deletingLastPathComponent().lastPathComponent) ?? 0 }
            let selection = ChatAttachmentSelection.withoutFolders(files)
            try ChatAttachmentSelection.requireAvailable(selection.files)
            for file in selection.files { NativeGeneratedFiles.shared.record(file, .promised) }
            return .init(files: selection.files, generatedFiles: Set(selection.files), skippedFolders: selection.folders)
        } catch {
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
            if error is CancellationError || error is ChatTransferError { throw error }
            throw ChatTransferError(interfaceKey: "The other app could not provide this file. Save it first, then drop the saved file.")
        }
    }
}
