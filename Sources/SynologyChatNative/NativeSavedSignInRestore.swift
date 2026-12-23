import Combine
import Foundation

/// Cancelling retires this window's read, not the saved account. Security.framework
/// may continue waiting for macOS approval; its eventual result has no authority
/// to connect a dismissed or replacement sign-in window.
@MainActor final class NativeSavedSignInRestore: ObservableObject {
    enum Failure: Equatable { case missing, unreadable }
    @Published private(set) var working = false
    private var request: UUID?
    private var task: Task<Void, Never>?

    @discardableResult func start(load: @escaping () async throws -> ChatAccount? = { try await ChatAccountKeychain.loadAsync() },
               onSignIn: @escaping @MainActor (ChatAccount) async -> Void,
               onFailure: @escaping @MainActor (Failure) -> Void) -> Task<Void, Never>? {
        guard !working else { return nil }
        let ticket = UUID()
        request = ticket; working = true
        task = Task { @MainActor [weak self] in
            guard self?.request == ticket, !Task.isCancelled else { return }
            do {
                let account = try await load()
                guard let self, self.request == ticket, !Task.isCancelled else { return }
                self.finish(ticket)
                guard let account else { onFailure(.missing); return }
                ChatSessionLog.note("read from the saved sign-in")
                // Release ownership before the successful callback dismisses
                // its sheet. onDisappear must not cancel model.connect().
                await onSignIn(account)
            } catch {
                guard let self, self.request == ticket, !Task.isCancelled else { return }
                self.finish(ticket)
                onFailure(.unreadable)
            }
        }
        return task
    }

    func cancel() {
        request = nil
        let pending = task; task = nil
        working = false
        pending?.cancel()
    }

    private func finish(_ ticket: UUID) {
        guard request == ticket else { return }
        request = nil; task = nil; working = false
    }
}
