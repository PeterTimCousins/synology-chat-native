import Foundation
import Darwin

/// Official private.key files contain a Base64-encoded 32-byte private key.
/// Import is local, bounded and read-only; the account's public key is checked
/// separately before any key enters the session.
enum NativeEncryptionKeyFile {
    static let maximumBytes = 200
    static func decode(_ bytes:Data) throws -> Data {
        guard !bytes.isEmpty,bytes.count <= maximumBytes,
              let text = String(data:bytes.starts(with:[0xef,0xbb,0xbf]) ? bytes.dropFirst(3) : bytes,encoding:.utf8) else { throw ChatCryptoError.invalidKey }
        let key = try ChatContentCrypto.decodeBase64(text)
        guard key.count == 32 else { throw ChatCryptoError.invalidKey }
        return key
    }
    static func load(_ file:URL) throws -> Data {
        try Task.checkCancellation()
        guard file.isFileURL,(file.host == nil || file.host == "" || file.host == "localhost"),!file.path.contains("\0") else { throw ChatCryptoError.invalidKey }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let fd = Darwin.open(file.path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ChatCryptoError.invalidKey }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd,&before) == 0,(before.st_mode & S_IFMT) == S_IFREG,
              before.st_size > 0,before.st_size <= maximumBytes else { throw ChatCryptoError.invalidKey }
        let bytes = try handle.read(upToCount:maximumBytes+1) ?? Data()
        var after = stat()
        guard fstat(fd,&after) == 0,before.st_dev == after.st_dev,before.st_ino == after.st_ino,before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              bytes.count == Int(before.st_size) else { throw ChatCryptoError.invalidKey }
        try Task.checkCancellation()
        return try decode(bytes)
    }
    static func read(_ file:URL) async throws -> Data {
        let work = Task.detached(priority:.userInitiated) { try load(file) }
        return try await withTaskCancellationHandler(operation:{ try await work.value },onCancel:{ work.cancel() })
    }

    /// Commit canonical official-format text with private permissions from the
    /// moment it is created. Never write through an existing destination link.
    static func save(_ contents: Data, to file: URL) throws {
        let key = try decode(contents)
        guard contents == Data(key.base64EncodedString().utf8), file.isFileURL,
              (file.host == nil || file.host == "" || file.host == "localhost"),
              !file.hasDirectoryPath, !file.path.contains("\0") else { throw ChatCryptoError.invalidKey }
        let name = file.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw ChatCryptoError.invalidKey }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let directory = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(directory) }
        func validateDestination() throws {
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileWriteInvalidFileName) }
            } else if errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
        }
        try validateDestination()
        let temporary = ".chat-private-key-" + UUID().uuidString
        let fd = Darwin.openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(fd); _ = unlinkat(directory, temporary, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try contents.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        try validateDestination()
        guard renameat(directory, temporary, directory, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
        _ = fsync(directory)
    }
}

struct ChatEncryptionUnlockScope:Equatable {
    let account:Int
    let ownerID:Int64
    let keyGeneration:Int
    let pairFingerprint:String
}
