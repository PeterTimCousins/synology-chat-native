import Foundation

/// Lets reads of the same answer that run at the same moment share one request. Nothing is kept afterwards,
/// so a read that starts after another has finished always asks the server again.
final class ChatSharedReads: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [String: (id: UUID, task: Task<(Data, URLResponse), Error>)] = [:]

    func data(for key: String, read: @escaping @Sendable () async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        let task = current(key, read)
        let result = await task.result
        try Task.checkCancellation()
        return try result.get()
    }

    private func current(_ key: String, _ read: @escaping @Sendable () async throws -> (Data, URLResponse)) -> Task<(Data, URLResponse), Error> {
        lock.lock(); defer { lock.unlock() }
        if let known = running[key] { return known.task }
        let id = UUID()
        // Not a child of the first caller: another one may still need the answer when that caller is cancelled.
        let task = Task { [weak self] in
            defer { self?.finish(key, id) }
            return try await read()
        }
        running[key] = (id, task)
        return task
    }
    private func finish(_ key: String, _ id: UUID) { lock.lock(); if running[key]?.id == id { running[key] = nil }; lock.unlock() }
    /// Who already waits still gets the answer; the next read asks the server again.
    func forget(_ key: String) { lock.lock(); running[key] = nil; lock.unlock() }
}
