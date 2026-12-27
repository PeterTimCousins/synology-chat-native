import SwiftUI

/// Reviewed files on their way to the server, one at a time and in the order they were sent.
/// Each batch keeps its own conversation and thread, so nothing here depends on what is open.
@MainActor final class NativeUploadQueue: ObservableObject {
    /// Offline files wait for the connection. Refused ones go back to the person.
    enum Readiness { case ready, offline, refused }

    struct Delivery {
        let readiness: () -> Readiness
        let send: (NativeAttachmentItem, @escaping ChatUploadProgressCallback) async throws -> ChatPost
        let received: (ChatPost, NativeAttachmentItem) -> Void
    }

    struct Job: Identifiable {
        enum State { case waiting, uploading, stopped }
        let batch: NativeAttachmentBatch
        fileprivate(set) var state: State
        fileprivate var delivery: Delivery?
        /// A batch that waited for the connection must not repeat what was already refused.
        fileprivate var started = false
        var id: UUID { batch.id }
    }

    @Published private(set) var jobs: [Job] = [] { didSet { jobsChanged() } }
    @Published private(set) var progress: ChatUploadProgress?
    private var running: UUID?
    private var task: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private let jobsChanged: () -> Void
    private let ended: (NativeAttachmentBatch, Job.State?) -> Void

    /// `ended` receives nil when every file was confirmed.
    init(jobsChanged: @escaping () -> Void = {}, ended: @escaping (NativeAttachmentBatch, Job.State?) -> Void = { _, _ in }) {
        self.jobsChanged = jobsChanged
        self.ended = ended
    }

    var isActive: Bool { jobs.contains { $0.state != .stopped } }
    /// Stopped uploads with nothing but unconfirmed files left are not unsent work.
    var hasUnsentFiles: Bool { jobs.contains { $0.state != .stopped || $0.batch.unsentCount > 0 } }
    func isActive(in channelID: Int64) -> Bool { jobs.contains { $0.batch.channelID == channelID && $0.state != .stopped } }
    /// A thread shows its own files. The conversation also shows those of its threads, so they are never out of reach.
    func jobs(channelID: Int64?, rootID: Int64?) -> [Job] {
        jobs.filter { $0.batch.channelID == channelID && (rootID == nil || $0.batch.rootID == rootID) }
    }

    func add(_ batch: NativeAttachmentBatch, delivery: Delivery) {
        guard !jobs.contains(where: { $0.id == batch.id }) else { return }
        batch.hasLeftReview = true
        jobs.append(.init(batch: batch, state: .waiting, delivery: delivery))
        resume()
    }

    /// Keeps files that still need the person after their review closes.
    func keep(_ batch: NativeAttachmentBatch) {
        guard !batch.items.isEmpty, !batch.finished, !jobs.contains(where: { $0.id == batch.id }) else { return }
        jobs.append(.init(batch: batch, state: .stopped))
    }

    func takeStopped(_ id: UUID) -> NativeAttachmentBatch? {
        guard let index = jobs.firstIndex(where: { $0.id == id && $0.state == .stopped }) else { return nil }
        return jobs.remove(at: index).batch
    }

    /// The files stay available. One that was almost or entirely sent is reported as unconfirmed.
    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[index].state {
        case .uploading: task?.cancel()
        case .waiting: jobs[index].state = .stopped; jobs[index].delivery = nil
        case .stopped: break
        }
    }

    /// Stops these uploads and forgets them. The caller owns what is returned.
    func drop(where matches: (NativeAttachmentBatch) -> Bool) -> [NativeAttachmentBatch] {
        let dropped = jobs.filter { matches($0.batch) }
        guard !dropped.isEmpty else { return [] }
        if dropped.contains(where: { $0.state == .uploading }) { task?.cancel(); endRun() }
        jobs.removeAll { job in dropped.contains { $0.id == job.id } }
        resume()
        return dropped.map(\.batch)
    }

    /// Starts the first batch that can be sent now. Also called when the connection returns.
    func resume() {
        guard running == nil,
              let index = jobs.firstIndex(where: { $0.state == .waiting && $0.delivery?.readiness() != .offline }),
              let delivery = jobs[index].delivery else { return }
        let batch = jobs[index].batch, resuming = jobs[index].started, run = UUID()
        running = run
        jobs[index].state = .uploading; jobs[index].started = true
        // Without this the app may be put to sleep while its window is closed.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Uploading files")
        task = Task { [weak self] in
            let outcome = await batch.run(resuming: resuming, canContinue: { delivery.readiness() == .ready }, send: { [weak self] item in
                if self?.running == run { self?.progress = ChatUploadProgress(id: item.id) }
                let amount = SentAmount()
                do { return try await delivery.send(item) { sent, total in
                    amount.set(sent, of: total)
                    Task { @MainActor [weak self] in
                        guard let self, self.running == run else { return }
                        self.progress?.update(id: item.id, sent: sent, total: total)
                    }
                } } catch where error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw amount.isClearlyIncomplete ? NativeUploadCutShort() : error
                } catch let lost as ChatTransferError where lost.endedWithoutAnswer && amount.isClearlyIncomplete {
                    throw ChatAttachmentPreflightFailure(ChatAPIError.connection)
                }
            }, received: delivery.received)
            self?.finish(batch, run: run, outcome: outcome, delivery: delivery)
        }
    }

    private func finish(_ batch: NativeAttachmentBatch, run: UUID, outcome: NativeAttachmentBatch.RunOutcome, delivery: Delivery) {
        // A dropped run may end after another one has started.
        guard running == run else { return }
        endRun()
        defer { resume() }
        guard let index = jobs.firstIndex(where: { $0.id == batch.id }) else { return }
        if batch.finished {
            jobs.remove(at: index)
            ended(batch, nil)
        } else if outcome == .paused, delivery.readiness() != .refused {
            jobs[index].state = .waiting
        } else {
            jobs[index].state = .stopped; jobs[index].delivery = nil
            ended(batch, .stopped)
        }
    }

    private func endRun() {
        running = nil; task = nil; progress = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    /// Text put back into a composer goes in front of anything written there since.
    static func text(_ returned: String, before newer: String) -> String {
        newer.isEmpty ? returned : returned + (returned.hasSuffix("\n") ? "" : "\n") + newer
    }
}

extension NativeChatPreviewModel {
    /// Files handed over for sending that did not reach the server. An open review has taken them out of the queue.
    var hasUnsentFiles: Bool { uploads.hasUnsentFiles || attachmentBatch.map { $0.hasLeftReview && $0.unsentCount > 0 } == true }
    var hasUnsentEncryptedFiles: Bool {
        uploads.jobs.contains { $0.batch.encrypted && ($0.state != .stopped || $0.batch.unsentCount > 0) }
            || attachmentBatch.map { $0.encrypted && $0.unsentCount > 0 } == true
    }
    /// The review belongs to the open thread, or else to the main window. It must always have a window,
    /// because an open review holds back sending everywhere.
    func presentsAttachmentReview(inThread: Bool) -> Bool {
        guard let batch = attachmentBatch else { return false }
        return inThread == (batch.rootID != nil && batch.rootID == threadRoot?.id)
    }
}

/// The person stopped a file while part of it was still here, so the server cannot have posted it.
struct NativeUploadCutShort: Error {}

private final class SentAmount: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: Int64 = 0, total: Int64 = 0
    func set(_ sent: Int64, of total: Int64) { lock.lock(); self.sent = max(self.sent, sent); self.total = total; lock.unlock() }
    /// The last piece may have left before it was counted.
    var isClearlyIncomplete: Bool { lock.lock(); defer { lock.unlock() }; return total - sent > 1_048_576 }
}

/// Uploads of the open conversation or thread, above its composer.
struct NativeUploadQueueView: View {
    let model: NativeChatPreviewModel
    @ObservedObject var queue: NativeUploadQueue
    let channelID: Int64?
    var rootID: Int64?

    init(model: NativeChatPreviewModel, channelID: Int64?, rootID: Int64? = nil) {
        self.model = model; queue = model.uploads; self.channelID = channelID; self.rootID = rootID
    }

    var body: some View {
        let jobs = queue.jobs(channelID: channelID, rootID: rootID)
        if !jobs.isEmpty {
            if jobs.count > 3 { ScrollView { rows(jobs) }.frame(height: 132) } else { rows(jobs) }
            Divider()
        }
    }

    private func rows(_ jobs: [NativeUploadQueue.Job]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(jobs) { job in
                NativeUploadQueueRow(model: model, batch: job.batch, state: job.state,
                                     progress: job.state == .uploading ? queue.progress : nil, namesThread: rootID == nil)
            }
        }.padding(.horizontal, 20).padding(.vertical, 8)
            .accessibilityElement(children: .contain).accessibilityLabel("File uploads")
    }
}

struct NativeUploadQueueRow: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject var batch: NativeAttachmentBatch
    let state: NativeUploadQueue.Job.State
    let progress: ChatUploadProgress?
    var namesThread = false

    private var current: Int? { batch.items.firstIndex { $0.state == .sending } }

    var title: String {
        switch state {
        case .waiting:
            return NativeLocalizedStrings.count(model.liveStatus == .live ? "%lld files waiting to upload" : "%lld files waiting for the connection",
                                                Int64(batch.queuedCount))
        case .uploading:
            guard let current else { return NativeLocalizedStrings.text("Uploading files…") }
            let name = batch.items[current].displayName
            return batch.items.count == 1 ? NativeLocalizedStrings.object("Uploading %@", name)
                : NativeLocalizedStrings.objects("Uploading %@ (%@)", name, "\(current + 1)/\(batch.items.count)")
        case .stopped:
            var parts: [String] = []
            if batch.unsentCount > 0 { parts.append(NativeLocalizedStrings.count("%lld files not sent", Int64(batch.unsentCount))) }
            if batch.unconfirmedCount > 0 { parts.append(NativeLocalizedStrings.count("%lld uploads need checking", Int64(batch.unconfirmedCount))) }
            return parts.joined(separator: " · ")
        }
    }
    private var amount: String? {
        guard state == .uploading, let current else { return nil }
        return batch.items[current].nasFile == nil ? progress?.label : NativeLocalizedStrings.text("Copying from the NAS…")
    }

    var body: some View {
        HStack(spacing: 10) {
            switch state {
            case .uploading:
                ProgressView(value: progress?.fraction).progressViewStyle(.linear).frame(width: 80)
                    .accessibilityLabel("Attachment upload progress")
            case .waiting: Image(systemName: "clock").foregroundColor(NativeChatColors.muted).accessibilityHidden(true)
            case .stopped: Image(systemName: "exclamationmark.triangle").foregroundColor(NativeChatColors.warning).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: namesThread && batch.rootID != nil ? NativeLocalizedStrings.object("Thread: %@", title) : title)
                    .font(.nativeInterface).lineLimit(1).truncationMode(.middle)
                if let amount { Text(verbatim: amount).font(.nativeDetail).foregroundColor(NativeChatColors.muted).lineLimit(1) }
            }
            Spacer(minLength: 0)
            if state == .stopped {
                Button("Review files…") { model.reviewUploads(batch.id) }
                    .disabled(model.attachmentBatch != nil || model.preparingComposerAttachment || model.isEditingMessage)
                if batch.unconfirmedCount == 0 {
                    Button { model.discardUploads(batch.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("Discard files")
                        .help("Removes these files from Chat. Unsent text returns to the message field.")
                }
            } else {
                Button("Cancel upload") { model.uploads.cancel(batch.id) }
            }
        }.controlSize(.small)
            .onChange(of: state) { if $0 == .stopped { announce(title) } }
            .accessibilityElement(children: .contain)
    }

    private func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}
