import AppKit
import Combine

/// Owns the save chooser, never the private key. Export bytes are requested only
/// after the chooser returns and the original unlocked account is revalidated.
@MainActor final class NativeEncryptionKeyExport: ObservableObject {
    @Published private(set) var busy = false
    private var request: UUID?
    private var panel: NSSavePanel?

    func cancel() {
        request = nil; busy = false
        let previous = panel; panel = nil; previous?.cancel(nil)
    }

    func save(chooseDestination: (() async -> URL?)? = nil,
              check: () throws -> Void, contents: () throws -> Data) async throws -> Bool {
        guard !busy else { throw CancellationError() }
        try Task.checkCancellation(); try check()
        let token = UUID(); request = token; busy = true
        defer { if request == token { request = nil; busy = false; panel = nil } }
        return try await withTaskCancellationHandler(operation: {
            let destination: URL?
            if let chooseDestination { destination = await chooseDestination() }
            else {
                let chooser = NSSavePanel()
                chooser.title = NativeLocalizedStrings.text("Save private key")
                chooser.nameFieldStringValue = "private.key"
                chooser.canCreateDirectories = true
                panel = chooser
                let accepted = await withCheckedContinuation { continuation in
                    chooser.begin { continuation.resume(returning: $0 == .OK) }
                }
                destination = accepted ? chooser.url : nil
            }
            try Task.checkCancellation()
            guard request == token else { throw CancellationError() }
            try check()
            guard let destination else { return false }
            // No suspension between scope validation, key access and commit.
            try NativeEncryptionKeyFile.save(contents(), to: destination)
            return true
        }, onCancel: {
            Task { @MainActor in if self.request == token { self.cancel() } }
        })
    }
}
