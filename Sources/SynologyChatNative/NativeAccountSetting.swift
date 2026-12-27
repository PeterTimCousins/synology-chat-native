import SwiftUI

/// One group of settings kept by the server. A change is saved at once; what is shown
/// afterwards is always what the server confirmed.
@MainActor final class NativeAccountSetting<Snapshot, Value: Equatable>: ObservableObject {
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var value: Value?
    @Published private(set) var busy = false
    @Published private(set) var failure: String?
    private let read: (Snapshot) -> Value
    private var load: (() async throws -> Snapshot)?
    private var save: ((Snapshot, Value) async throws -> Snapshot)?
    private var accepts: (Snapshot, Value) -> Bool = { _, _ in true }
    private var loading: Task<Void, Never>?
    private(set) var task: Task<Void, Never>?
    private var onScreen = false
    private var unseen: ((String) -> Void)?

    init(read: @escaping (Snapshot) -> Value) { self.read = read }

    func start(load: @escaping () async throws -> Snapshot, save: @escaping (Snapshot, Value) async throws -> Snapshot,
               accepts: @escaping (Snapshot, Value) -> Bool = { _, _ in true }, unseen: ((String) -> Void)? = nil) {
        self.load = load; self.save = save; self.accepts = accepts; self.unseen = unseen; onScreen = true
        refresh()
    }

    /// Leaving the screen ends a read. A change that is being saved is finished, and `unseen` is told when that fails.
    func stop() { loading?.cancel(); onScreen = false }

    func refresh() {
        guard !busy, load != nil else { return }
        failure = nil
        begin()
        let shown = value
        loading = Task { [self] in await reload(from: shown); end(); saveChanges() }
        task = loading
    }

    func set(_ new: Value) {
        guard snapshot != nil, value != new else { return }
        value = new; failure = nil
        saveChanges()
    }

    /// For an action that has its own request, such as pausing notifications for an hour.
    func perform(_ action: @escaping (Snapshot) async throws -> Snapshot) {
        guard !busy, let before = snapshot else { return }
        failure = nil
        let shown = value
        run(from: shown) { try await action(before) } finished: { [self] updated in
            let untouched = value == read(before)
            snapshot = updated
            if untouched { value = read(updated) }
        }
    }

    private func saveChanges() {
        guard !busy, let save, let snapshot, let requested = value, requested != read(snapshot), accepts(snapshot, requested) else { return }
        run(from: requested, saving: requested) { try await save(snapshot, requested) } finished: { [self] updated in
            self.snapshot = updated
            // Something else may have been chosen while this was being saved.
            if value == requested { value = read(updated) }
        }
    }

    private func run(from shown: Value?, saving requested: Value? = nil, _ action: @escaping () async throws -> Snapshot, finished: @escaping (Snapshot) -> Void) {
        begin()
        task = Task { [self] in
            do {
                finished(try await action())
                failure = nil
                end(); saveChanges()
            } catch {
                if !(error is CancellationError) { failure = Self.message(error) }
                // The answer may have been lost after the server made the change, so ask what is true now.
                await reload(from: shown)
                if let requested, snapshot.map(read) == requested { failure = nil }
                end()
                // Something else that was chosen meanwhile has not been tried yet.
                if value != shown { saveChanges() }
                if !busy, !onScreen, let failure { unseen?(failure) }
            }
        }
    }

    /// `shown` is what the screen showed when this began. Anything chosen since then is kept, and so is
    /// the state it was compared with, because saving it must not undo a change made elsewhere.
    private func reload(from shown: Value?) async {
        for attempt in 1...3 {
            do {
                guard let updated = try await load?(), !Task.isCancelled else { return }
                let current = read(updated)
                if value == shown || value == current { snapshot = updated; value = current }
                else if shown == current { snapshot = updated }
                return
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                // The screen that was open before may still be ending its own request.
                if attempt < 3, (try? await Task.sleep(nanoseconds: 300_000_000)) != nil { continue }
                if let snapshot { value = read(snapshot) }
                if failure == nil { failure = Self.message(error) }
            }
        }
    }
    private func begin() { busy = true }
    private func end() { busy = false }
    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not reach the server. Try again.")
    }
}

/// Shows progress while the first values are read, and a problem with a way to try again.
struct NativeAccountSettingStatus<Snapshot, Value: Equatable>: View {
    @ObservedObject var setting: NativeAccountSetting<Snapshot, Value>
    var body: some View {
        if let failure = setting.failure {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label(failure, systemImage: "exclamationmark.circle").font(.nativeInterface).foregroundColor(NativeChatColors.warning)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Refresh") { setting.refresh() }.buttonStyle(NativeDialogButtonStyle()).disabled(setting.busy)
            }
        } else if setting.snapshot == nil, setting.busy {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Loading…").foregroundColor(NativeChatColors.muted) }.font(.nativeInterface)
        }
    }
}

/// A choice from a list, with the menu at the end of the line.
struct NativeSettingsMenu<Choice: Hashable>: View {
    let title: String
    @Binding var selection: Choice
    let choices: [(Choice, String)]
    init(_ title: String, selection: Binding<Choice>, choices: [(Choice, String)]) { self.title = title; _selection = selection; self.choices = choices }
    var body: some View {
        HStack(spacing: 12) {
            Text(NativeLocalizedStrings.text(title)).font(.nativeInterface).fixedSize(horizontal: false, vertical: true).accessibilityHidden(true)
            Spacer(minLength: 0)
            Picker(NativeLocalizedStrings.text(title), selection: $selection) {
                ForEach(choices, id: \.0) { Text(verbatim: $0.1).tag($0.0) }
            }.pickerStyle(.menu).labelsHidden().frame(maxWidth: 260, alignment: .trailing).fixedSize(horizontal: true, vertical: false)
        }
    }
}

struct NativeSettingsNote: View {
    let text: String
    init(_ text: String) { self.text = NativeLocalizedStrings.text(text) }
    init(verbatim text: String) { self.text = text }
    var body: some View {
        Text(verbatim: text).font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
    }
}
