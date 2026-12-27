import Foundation

/// Shared local-reference and batch-size rules for picker, paste and drag input.
/// Availability is checked again immediately before upload because files can
/// disappear or change after the user reviews them.
enum ChatAttachmentSelection {
    static let maximumFiles = 100
    static let maximumReferenceBytes = 16_384
    static func localReference(_ data:Data) throws -> URL {
        guard !data.isEmpty,data.count <= maximumReferenceBytes,let text = String(data:data,encoding:.utf8),!text.contains("\0"),!text.lowercased().contains("%00"),
              let file = URL(string:text),file.isFileURL,file.path.hasPrefix("/"),!file.path.contains("\0"),
              file.host == nil || file.host == "" || file.host?.lowercased() == "localhost",
              file.user == nil,file.password == nil,file.port == nil,file.query == nil,file.fragment == nil else {
            throw ChatTransferError(interfaceKey:"Choose saved local files. Web links and promised files are not attachments.")
        }
        return file
    }
    static func validateCount(inputCount:Int,additionCount:Int,existingCount:Int = 0) throws {
        guard inputCount >= 0,inputCount <= maximumFiles,additionCount >= 0,
              existingCount >= 0,existingCount <= maximumFiles,additionCount <= maximumFiles-existingCount else {
            throw ChatTransferError(interfaceKey:"Review up to 100 files at once, including files already in this review. No files were added.")
        }
    }
    static func localFiles(_ files:[URL],existing:[URL] = [],existingCount:Int = 0) throws -> [URL] {
        try validateCount(inputCount:files.count,additionCount:0,existingCount:existingCount)
        // Validate every reference before deduplication; never keep only a valid prefix.
        for file in files { _ = try localReference(Data(file.absoluteString.utf8)) }
        var known = Set(existing.map(\.standardizedFileURL))
        let additions = files.filter { known.insert($0.standardizedFileURL).inserted }
        try validateCount(inputCount:files.count,additionCount:additions.count,existingCount:existingCount)
        return additions
    }
    static func isFolder(_ file:URL) -> Bool { (try? file.resourceValues(forKeys:[.isDirectoryKey]))?.isDirectory == true }
    /// Leaves folders out of a mixed selection. A selection with nothing but folders
    /// is returned whole, so that it is refused with an explanation.
    static func withoutFolders(_ files:[URL]) -> (files:[URL],folders:[URL]) {
        let folders = files.filter(isFolder)
        guard !folders.isEmpty,folders.count < files.count else { return (files,[]) }
        return (files.filter { !folders.contains($0) },folders)
    }
    static func requireAvailable(_ files:[URL]) throws {
        for file in files {
            try Task.checkCancellation()
            guard let values = try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.isReadableKey]),
                  values.isRegularFile == true,values.isSymbolicLink != true,values.isReadable == true else {
                throw ChatTransferError(interfaceKey:"A selected file is unavailable or unreadable. Choose saved files rather than folders or shortcuts.")
            }
        }
    }
}

/// This error means that the server cannot have received the whole Post/create upload.
/// It must never classify an unknown post-dispatch outcome as safe.
struct ChatAttachmentPreflightFailure:LocalizedError {
    let message:String
    /// False when the connection, the server, the sign-in or a cancelled upload was the reason. The same file can then be sent later.
    let concernsFile:Bool
    init(_ error:Error) {
        concernsFile = !Self.isOutsideFile(error)
        let detail = error is CancellationError ? "Attachment preparation stopped." :
            Self.isDiskFull(error) ? NativeLocalizedStrings.text("Could not prepare the attachment. Check available disk space.") :
            (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not prepare this attachment.")
        message = detail + " This file was not sent."
    }
    var errorDescription:String? { message }
    private static func isDiskFull(_ error:Error) -> Bool {
        let error = error as NSError,cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError
            || [error,cause].contains { $0?.domain == NSPOSIXErrorDomain && $0?.code == Int(ENOSPC) }
    }
    /// Before an upload the server is asked only about its settings, the account and the conversation, so its
    /// failures say nothing about the file. `readingFile` is for a NAS file, which the server itself looks up.
    static func isOutsideFile(_ error:Error,readingFile:Bool = false) -> Bool {
        if error is CancellationError { return true }
        guard let error = error as? ChatAPIError else { return false }
        guard readingFile else { return true }
        switch error {
        case .invalidResponse, .package: return false
        case .server(let code): return code == 117 || error.stopsFollowingFiles
        default: return true
        }
    }
}

extension ChatAPIError {
    /// The next file would get the same answer, so an upload stops instead of asking again.
    var stopsFollowingFiles:Bool {
        switch self {
        case .server(105),.server(403),.server(404),.server(411),.server(413),.server(414),.server(416),.server(505),.server(603): return true
        default: return isExpiredSession
        }
    }
}
