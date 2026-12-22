import Foundation
import CryptoKit
import Darwin

/// Preview-only local input. Secrets are decoded inside the app and never bound
/// to a visible field, copied to Keychain, executed as shell syntax or logged.
enum NativePrivateSignInFile {
    enum Failure: Error, Equatable { case missing, unsafe, invalid }
    static let maximumBytes = 16 * 1024
    static var location: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Chat Native Preview", isDirectory: true).appendingPathComponent("private-sign-in.json")
    }
    struct Credentials: Decodable, CustomStringConvertible, CustomDebugStringConvertible {
        let server: String
        let username: String
        private let password: String
        private enum Keys: String, CodingKey { case server, username, password }
        private struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: Key.self)
            guard Set(keys.allKeys.map(\.stringValue)) == Set(["server", "username", "password"]) else { throw Failure.invalid }
            let fields = try decoder.container(keyedBy: Keys.self)
            server = try fields.decode(String.self, forKey: .server)
            username = try fields.decode(String.self, forKey: .username)
            password = try fields.decode(String.self, forKey: .password)
            guard !server.isEmpty, server.utf8.count <= 2048, !server.contains(where: { $0.isWhitespace }),
                  let url = URLComponents(string: server), url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, ["", "/"].contains(url.path),
                  !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, username.utf8.count <= 256,
                  !password.isEmpty, password.utf8.count <= 4096 else { throw Failure.invalid }
        }
        var description: String { "[private local sign-in]" }
        var debugDescription: String { description }
        var identity: ChatSignInIdentity { .init(address: server, username: username, asGuest: false) }
        var scopeFingerprint: String {
            var bytes = Data("ChatNativeLocalSignIn-v1\0".utf8)
            for value in [server, username, password] {
                let data = Data(value.utf8); var size = UInt64(data.count).bigEndian
                withUnsafeBytes(of: &size) { bytes.append(contentsOf: $0) }; bytes.append(data)
            }
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        func signIn(otp: String, using authentication: ChatAuthentication = ChatAuthentication()) async throws -> ChatAccount {
            try await authentication.signIn(address: server, username: username, password: password, otp: otp)
        }
    }
    static func decode(_ data: Data) throws -> Credentials {
        guard !data.isEmpty, data.count <= maximumBytes else { throw Failure.invalid }
        do { return try JSONDecoder().decode(Credentials.self, from: data) }
        catch { throw Failure.invalid }
    }
    static func load(_ file: URL) throws -> Credentials { try decode(loadData(file)) }
    static func loadData(_ file: URL, limit: Int = maximumBytes) throws -> Data {
        try withDirectory(for: file) { directory in
            try loadData(named: file.lastPathComponent, in: directory, limit: limit)
        }
    }

    private static func withDirectory<T>(for file: URL, exclusive: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        try Task.checkCancellation()
        guard file.isFileURL, (file.host == nil || file.host == "" || file.host == "localhost"), !file.path.contains("\0") else { throw Failure.unsafe }
        let directory = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw errno == ENOENT ? Failure.missing : Failure.unsafe }
        defer { Darwin.close(directory) }
        var parent = stat()
        guard fstat(directory, &parent) == 0, parent.st_uid == getuid(), parent.st_mode & 0o077 == 0 else { throw Failure.unsafe }
        if exclusive {
            // Cache writers and conditional removals in separate previews share this lock.
            while flock(directory, LOCK_EX) != 0 {
                guard errno == EINTR else { throw Failure.unsafe }
                try Task.checkCancellation()
            }
            try Task.checkCancellation()
        }
        return try body(directory)
    }

    private static func loadData(named name: String, in directory: Int32, limit: Int) throws -> Data {
        let fd = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? Failure.missing : Failure.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_uid == getuid(), before.st_mode & 0o077 == 0,
              before.st_nlink == 1, before.st_size > 0, before.st_size <= limit else { throw Failure.unsafe }
        let data: Data
        do { data = try handle.read(upToCount: limit + 1) ?? Data() } catch { throw Failure.invalid }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, before.st_uid == after.st_uid, before.st_mode == after.st_mode, after.st_nlink == 1,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              data.count == Int(before.st_size) else { throw Failure.unsafe }
        try Task.checkCancellation()
        return data
    }
    static func saveData(_ data: Data, to file: URL) throws {
        guard file.isFileURL, !data.isEmpty, data.count <= 64 * 1024 else { throw Failure.invalid }
        try withDirectory(for: file, exclusive: true) { directory in
            let temporary = ".private-session-" + UUID().uuidString
            let fd = Darwin.openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.unsafe }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close(); _ = unlinkat(directory, temporary, 0) }
            guard fchmod(fd, 0o600) == 0 else { throw Failure.unsafe }
            do { try handle.write(contentsOf: data); try handle.synchronize() } catch { throw Failure.invalid }
            try Task.checkCancellation()
            guard renameat(directory, temporary, directory, file.lastPathComponent) == 0 else { throw Failure.unsafe }
            _ = fsync(directory)
        }
    }

    static func removeData(from file: URL, matching: (Data) throws -> Bool) throws {
        do {
            try withDirectory(for: file, exclusive: true) { directory in
                let data = try loadData(named: file.lastPathComponent, in: directory, limit: 64 * 1024)
                guard try matching(data) else { return }
                guard unlinkat(directory, file.lastPathComponent, 0) == 0 else { throw Failure.unsafe }
                _ = fsync(directory)
            }
        } catch Failure.missing { return }
    }
    static func read(_ file: URL = location) async throws -> Credentials {
        let task = Task.detached(priority: .userInitiated) { try load(file) }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
}
