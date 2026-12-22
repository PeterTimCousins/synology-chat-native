import Foundation
import Darwin

/// A server that ignores Range can still feed AVFoundation from a single growing
/// download. Only the available prefix can be read. The temporary file has no
/// directory entry and the last open descriptor owns its lifetime.
final class ChatSequentialMediaRead {
    private struct Reader {
        let range: ChatMediaByteRange
        let continuation: CheckedContinuation<Data, Error>
    }

    private let lock = NSLock()
    private let total: Int64
    private let onFailure: () -> Void
    private var file: FileHandle?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var suspended = false
    private var paused = false
    private var lastReadEnd: Int64 = 0
    private var readers: [UUID: Reader] = [:]
    private var received: Int64 = 0
    private var complete = false
    private var failure: Error?

    init(total: Int64, onFailure: @escaping () -> Void) {
        self.total = total
        self.onFailure = onFailure
    }

    var started: Bool { lock.withLock { file != nil || failure != nil } }
    var terminalError: Error? { lock.withLock { failure } }

    /// If two range probes arrive together, the first valid 200 owns the body.
    func adopt(_ response: HTTPURLResponse, session: URLSession, task: URLSessionDataTask) throws -> Bool {
        guard response.statusCode == 200, response.value(forHTTPHeaderField: "Content-Range") == nil,
              ["identity", nil].contains(response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()) else {
            throw ChatMediaRangeReadError.invalidResponse
        }
        if let length = response.value(forHTTPHeaderField: "Content-Length"),
           length.isEmpty || !length.utf8.allSatisfy({ (48...57).contains($0) }) || Int64(length) != total {
            throw ChatMediaRangeReadError.invalidResponse
        }
        return try lock.withLock {
            if let failure { throw failure }
            guard file == nil else { return false }
            var name = Array(FileManager.default.temporaryDirectory.appendingPathComponent("chat-playback.XXXXXX").path.utf8CString)
            let fd = mkstemp(&name)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            guard unlink(&name) == 0 else {
                Darwin.close(fd)
                throw CocoaError(.fileWriteUnknown)
            }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                Darwin.close(fd)
                throw CocoaError(.fileWriteUnknown)
            }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            self.session = session
            self.task = task
            return true
        }
    }

    func read(_ range: ChatMediaByteRange) async throws -> Data {
        guard range.total == total else { throw ChatMediaRangeReadError.invalidResponse }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    if let failure { continuation.resume(throwing: failure); return }
                    let reader = Reader(range: range, continuation: continuation)
                    if available(range) { deliver(reader) }
                    else { readers[id] = reader }
                    updateFlow()
                }
            }
        } onCancel: {
            self.lock.withLock {
                self.readers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
                self.updateFlow()
            }
        }
    }

    private func available(_ range: ChatMediaByteRange) -> Bool {
        range.end < received && (range.end < total - 1 || complete)
    }

    // All descriptor access and waiter ownership are serialized by lock.
    private func deliver(_ reader: Reader) {
        do {
            guard let file else { throw CancellationError() }
            try file.seek(toOffset: UInt64(reader.range.offset))
            let bytes = try file.read(upToCount: reader.range.expectedCount)
            guard let bytes, bytes.count == reader.range.expectedCount else { throw ChatMediaRangeReadError.invalidResponse }
            lastReadEnd = reader.range.end + 1
            reader.continuation.resume(returning: bytes)
        } catch { reader.continuation.resume(throwing: error) }
    }

    private func deliverAvailable() {
        for (id, reader) in readers where available(reader.range) {
            readers.removeValue(forKey: id)
            deliver(reader)
        }
    }

    func setPaused(_ value: Bool) {
        lock.withLock {
            paused = value
            updateFlow()
        }
    }

    // Follow AVFoundation's current reads. A distant seek can extend the prefix,
    // while an idle or abandoned seek should not download the rest of the file.
    private func updateFlow() {
        guard let task, failure == nil, !complete else { return }
        let wanted = readers.values.reduce(lastReadEnd) { max($0, $1.range.end + 1) }
        let ahead = received - wanted
        if received < total && (paused || ahead >= 1024 * 1024) {
            if !suspended { task.suspend(); suspended = true }
        } else if suspended && (received == total || ahead <= 64 * 1024) {
            task.resume()
            suspended = false
        }
    }

    func cancel() { finish(error: CancellationError()) }

    private func finish(error: Error) {
        let retired = lock.withLock { () -> URLSession? in
            guard failure == nil else { return nil }
            failure = error
            try? file?.close()
            file = nil
            for reader in readers.values { reader.continuation.resume(throwing: error) }
            readers.removeAll()
            task = nil
            defer { session = nil }
            return session
        }
        retired?.invalidateAndCancel()
        if retired != nil && !(error is CancellationError) { onFailure() }
    }

    func append(_ data: Data) {
        do {
            try lock.withLock {
                guard failure == nil, let file else { return }
                guard Int64(data.count) <= total - received else { throw ChatMediaRangeReadError.invalidResponse }
                try file.seek(toOffset: UInt64(received))
                try file.write(contentsOf: data)
                received += Int64(data.count)
                deliverAvailable()
                updateFlow()
            }
        } catch { finish(error: error) }
    }

    func end(_ session: URLSession, error: Error?) {
        if let error {
            finish(error: (error as? URLError)?.code == .cancelled ? CancellationError() : ChatMediaRangeReadError.connection)
            return
        }
        let valid = lock.withLock {
            guard failure == nil, received == total else { return false }
            complete = true
            task = nil
            self.session = nil
            deliverAvailable()
            return true
        }
        if valid { session.finishTasksAndInvalidate() }
        else { finish(error: ChatMediaRangeReadError.invalidResponse) }
    }
}
