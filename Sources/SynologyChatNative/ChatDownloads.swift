import Foundation
import Combine

/// A transfer receipt, never a stored NAS URL or session credential.
@MainActor final class ChatDownloadRecord: ObservableObject, Identifiable {
    enum State: String { case choosing, transferring, verifying, saved, replaced, cancelled, failed
        var active: Bool { [.choosing, .transferring, .verifying].contains(self) }
    }
    let id: UUID
    let postID: Int64
    let channelID: Int64
    @Published var filename: String
    let encrypted: Bool
    let startedAt: Date
    @Published var state: State = .choosing
    var savedPath: String?
    @Published var destination: URL?
    @Published var received: Int64 = 0
    @Published var expected: Int64 = 0
    @Published var fileBytes: Int64?
    @Published var sourceRemoved = false
    @Published var available = true
    @Published var failure: String?
    init(id: UUID, postID: Int64, channelID: Int64, filename: String, encrypted: Bool, startedAt: Date) { self.id = id; self.postID = postID; self.channelID = channelID; self.filename = filename; self.encrypted = encrypted; self.startedAt = startedAt }
    var fraction: Double? { expected > 0 ? min(1, Double(received) / Double(expected)) : nil }
    static func totalProgress(_ records: some Sequence<ChatDownloadRecord>) -> Double? {
        var received = 0.0, expected = 0.0
        for record in records where record.state == .transferring || record.state == .verifying {
            received += Double(record.received)
            expected += Double(record.expected)
        }
        return expected > 0 ? received / expected : nil
    }

    var progressLabel: String {
        switch state {
        case .choosing: return "Choosing save location…"
        case .verifying: return "Checking and saving…"
        case .saved: return available ? "Saved" + (fileBytes.map { " · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "") : "File is no longer at its saved location"
        case .replaced: return "Another download replaced this copy"
        case .failed: return failure ?? "Download failed"
        case .cancelled: return "Cancelled"
        case .transferring:
            let amount = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            return expected > 0 ? amount + " of " + ByteCountFormatter.string(fromByteCount: expected, countStyle: .file) : received > 0 ? amount : "Downloading…"
        }
    }
    func beginTransfer(to destination: URL, size: Int64?) {
        self.destination = destination
        filename = ChatMultipartBody.safeFilename(destination.lastPathComponent)
        expected = max(0, size ?? 0)
        state = .transferring
    }

    func progress(received: Int64, expected: Int64) {
        guard state == .transferring, received >= self.received, received >= 0 else { return }
        self.received = received
        if expected > 0 { self.expected = max(received, expected) }
    }
}

typealias ChatDownloadProgressCallback = @Sendable (Int64, Int64) -> Void

/// Throttle UI work without losing a final known-size progress update.
final class ChatDownloadProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var received: Int64 = -1
    private var expected: Int64 = 0
    private var emittedAt: TimeInterval = -.infinity
    private var pendingUpdate: UUID?
    private let callback: ChatDownloadProgressCallback
    init(_ callback: @escaping ChatDownloadProgressCallback) { self.callback = callback }
    func snapshot() -> (received: Int64, expected: Int64) { lock.lock(); defer { lock.unlock() }; return (max(0, received), expected) }
    func update(received: Int64, expected: Int64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        guard received >= 0, received >= self.received else { lock.unlock(); return }
        self.received = received
        if expected > 0 { self.expected = max(expected, received) }
        let remaining = 0.1 - (now - emittedAt)
        if remaining > 0, expected <= 0 || received < expected {
            if pendingUpdate == nil {
                let ticket = UUID()
                pendingUpdate = ticket
                DispatchQueue.global().asyncAfter(deadline: .now() + remaining) { [weak self] in self?.flush(ticket) }
            }
            lock.unlock()
            return
        }
        pendingUpdate = nil
        emittedAt = now
        let total = self.expected
        lock.unlock()
        callback(received, total)
    }

    private func flush(_ ticket: UUID) {
        lock.lock()
        guard pendingUpdate == ticket else { lock.unlock(); return }
        pendingUpdate = nil
        emittedAt = ProcessInfo.processInfo.systemUptime
        let bytes = received, total = expected
        lock.unlock()
        callback(bytes, total)
    }
}

@MainActor final class ChatDownloadPreferences: ObservableObject {
    static let folderKey = "nativeDownloads.lastFolder"
    static let asksKey = "nativeDownloads.asksWhereToSave"
    @Published private(set) var lastFolder: URL?
    /// Otherwise files go straight to the folder, as in a browser.
    @Published var asksWhereToSave: Bool { didSet { defaults?.set(asksWhereToSave, forKey: Self.asksKey) } }
    private let defaults: UserDefaults?
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        asksWhereToSave = defaults?.bool(forKey: Self.asksKey) ?? false
        if let path = defaults?.string(forKey: Self.folderKey), path.hasPrefix("/"), !path.contains("\0") { lastFolder = URL(fileURLWithPath: path, isDirectory: true) }
    }
    private static var usualFolder: URL? { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first }
    var initialFolder: URL? { lastFolder ?? Self.usualFolder }
    var usesOwnFolder: Bool { lastFolder.map { $0.standardizedFileURL.path != Self.usualFolder?.standardizedFileURL.path } == true }
    var ownFolderIsAvailable: Bool {
        var directory: ObjCBool = false
        return lastFolder.map { FileManager.default.fileExists(atPath: $0.path, isDirectory: &directory) && directory.boolValue } == true
    }
    static func standard() -> ChatDownloadPreferences { .init(defaults: .standard) }
    func chooseFolder(_ url: URL) {
        guard ChatSavedDownloadFile.validDestination(url) else { return }
        lastFolder = URL(fileURLWithPath: url.path, isDirectory: true); defaults?.set(lastFolder?.path, forKey: Self.folderKey)
    }
    func remember(destination: URL) {
        let folder = destination.deletingLastPathComponent()
        // Saving to the usual Downloads folder is not a choice of another one.
        guard destination.isFileURL, folder.standardizedFileURL != initialFolder?.standardizedFileURL else { return }
        // Downloads stands in for a chosen folder that is not connected now.
        if usesOwnFolder, !ownFolderIsAvailable, folder.standardizedFileURL.path == Self.usualFolder?.standardizedFileURL.path { return }
        chooseFolder(folder)
    }
    func reset() { lastFolder = nil; defaults?.removeObject(forKey: Self.folderKey) }
}


enum ChatSavedDownloadFile {
    static func validDestination(_ url: URL) -> Bool {
        url.isFileURL && (url.host?.isEmpty != false || url.host?.lowercased() == "localhost") && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil && url.path.hasPrefix("/") && !url.path.contains("\0")
    }
    static func suggestedDestination(filename: String, preferredFolder: URL?, pending: [URL]) async -> URL {
        let files = FileManager.default
        let downloads = files.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        var directory: ObjCBool = false
        let folder: URL
        if let preferredFolder, files.fileExists(atPath: preferredFolder.path, isDirectory: &directory), directory.boolValue {
            folder = preferredFolder
        } else {
            folder = downloads
        }
        let name = ChatMultipartBody.safeFilename(filename) as NSString
        let dot = name.range(of: ".", options: [.literal, .backwards])
        let split = dot.location == NSNotFound || dot.location == 0 ? name.length : dot.location
        var stem = name.substring(to: split), suffix = name.substring(from: split)
        var candidate = folder.appendingPathComponent(name as String, isDirectory: false)
        // A second save can begin while the first is still writing its temporary file.
        // Most volumes treat "Report" and "report" as one name.
        func key(_ url: URL) -> String { url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased() }
        let reserved = Set(pending.map(key))
        var number = 0
        var copy = ""
        while !Task.isCancelled {
            var entry = stat()
            let exists = lstat(candidate.path, &entry) == 0
            let tooLong = !exists && errno == ENAMETOOLONG
            if exists || reserved.contains(key(candidate)) {
                number += 1
                copy = number == 1 ? " copy" : " copy " + String(number)
            } else if tooLong, !stem.isEmpty || !suffix.isEmpty {
                // Let the volume decide its name limit. APFS accepts many valid
                // Unicode names whose UTF-8 representation exceeds 255 bytes.
                if !stem.isEmpty { stem.removeLast() } else { suffix.removeLast() }
            } else {
                break
            }
            let leaf = stem + copy + suffix
            candidate = folder.appendingPathComponent(leaf.isEmpty ? "attachment" : leaf, isDirectory: false)
        }
        return candidate
    }

    static func canonicalPath(at url: URL) -> String {
        // Read the current directory entry, including its on-disk spelling on
        // case-insensitive volumes. The caller may have used a parent symlink.
        let file = URL(fileURLWithPath: url.path)
        return (try? file.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
            ?? file.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func available(_ url: URL) -> Bool {
        guard validDestination(url), let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeRegular
    }
}
