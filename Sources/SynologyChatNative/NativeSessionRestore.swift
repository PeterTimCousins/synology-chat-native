import Foundation
import Network

/// How a sign-in or an attempt to restore one ended.
enum NativeConnectOutcome: Equatable {
    case connected, noSavedAccount
    /// The server could not be reached, so the saved sign-in may still be valid.
    case unreachable
    /// The server answered in a way that is also normal while Synology Chat is still starting.
    case starting
    case failed
    /// A newer sign-in, a sign-out or quitting took over.
    case superseded

    static func failure(_ error: Error) -> Self {
        if ChatReadReceiptRetry.isTransient(error) { return .unreachable }
        switch error {
        case ChatSignInError.connection, ChatAPIError.http(408), ChatAPIError.http(500...599),
             ChatQuickConnectError.discovery, ChatQuickConnectError.trustedConnection: return .unreachable
        case ChatAPIError.chatNotInstalled, ChatAPIError.invalidResponse, ChatAPIError.server(414), ChatAPIError.server(416),
             ChatAPIError.server(603): return .starting
        default: return .failed
        }
    }
}

/// Repeats a restore that failed only because the server could not be reached.
/// A server that has just come back also gets some time to start Synology Chat.
/// Everyone who asks while it runs shares the same loop.
@MainActor final class NativeSessionRestore {
    /// Calls back each time a network becomes available, until the returned closure is called.
    typealias NetworkWatch = (_ available: @escaping @MainActor () -> Void) -> () -> Void
    nonisolated static let firstDelay: TimeInterval = 2
    nonisolated static let longestDelay: TimeInterval = 300
    /// Together these give a server that is starting about ten minutes.
    nonisolated static let startingDelay: TimeInterval = 30
    nonisolated static let startingAttempts = 20
    /// How long a hidden app may wait before it shows that it is not signed in.
    nonisolated static let longestHiddenWait: TimeInterval = 300

    private let watchNetwork: NetworkWatch
    private let sleep: (TimeInterval) async throws -> Void
    private var key = UUID()
    private var task: Task<NativeConnectOutcome, Never>?
    private var pause: Task<Void, Never>?
    private var networkReturned = false
    var isRunning: Bool { task != nil }

    init(watchNetwork: @escaping NetworkWatch = NativeSessionRestore.watchPath,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.watchNetwork = watchNetwork
        self.sleep = sleep
    }

    func run(waiting: @escaping (Bool) -> Void, attempt: @escaping () async -> NativeConnectOutcome) async -> NativeConnectOutcome {
        if let task { return await task.value }
        let key = UUID()
        self.key = key
        let task = Task {
            let outcome = await repeatUntilReached(key, waiting: waiting, attempt: attempt)
            if self.key == key { self.task = nil; waiting(false) }
            return outcome
        }
        self.task = task
        return await task.value
    }

    func cancel() {
        key = UUID()
        task?.cancel(); task = nil
        pause?.cancel(); pause = nil
    }

    private func repeatUntilReached(_ key: UUID, waiting: (Bool) -> Void, attempt: () async -> NativeConnectOutcome) async -> NativeConnectOutcome {
        var delay = Self.firstDelay
        var startingAnswers = 0
        var stopWatching: (() -> Void)?
        defer { stopWatching?() }
        while true {
            networkReturned = false
            let outcome = await attempt()
            guard self.key == key else { return .superseded }
            switch outcome {
            case .unreachable: startingAnswers = 0
            case .starting:
                // Without an earlier failure to reach the server, this is a real problem to report.
                startingAnswers += 1
                guard stopWatching != nil, startingAnswers <= Self.startingAttempts else { return .failed }
                delay = Self.startingDelay
            default: return outcome
            }
            waiting(true)
            if stopWatching == nil {
                stopWatching = watchNetwork { [weak self] in
                    guard let self, self.key == key else { return }
                    self.networkReturned = true; self.pause?.cancel()
                }
            }
            // The network may already have returned during the attempt.
            if !networkReturned {
                let pause = Task { [sleep, delay] in _ = try? await sleep(delay) }
                self.pause = pause
                await pause.value
                guard self.key == key else { return .superseded }
            }
            delay = networkReturned ? Self.firstDelay : min(delay * 2, Self.longestDelay)
        }
    }

    /// The first report only describes the present network. A later one can also be a VPN coming up.
    nonisolated static func watchPath(_ available: @escaping @MainActor () -> Void) -> () -> Void {
        let monitor = NWPathMonitor()
        /// Only used on the monitor's queue.
        final class Reports: @unchecked Sendable { var started = false }
        let reports = Reports()
        monitor.pathUpdateHandler = { path in
            defer { reports.started = true }
            guard reports.started, path.status == .satisfied else { return }
            Task { @MainActor in available() }
        }
        monitor.start(queue: DispatchQueue(label: "native-session-restore"))
        return { monitor.cancel() }
    }
}
