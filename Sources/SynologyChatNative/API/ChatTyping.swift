import Foundation

/// The people typing in one conversation, keyed by thread. Zero is the main conversation.
/// Each server event replaces the previous one.
struct ChatTypingStatus: Equatable {
    let channelID: Int64
    let users: [Int64: [Int64]]

    init(channelID: Int64, users: [Int64: [Int64]]) { self.channelID = channelID; self.users = users }

    init?(_ event: ChatLiveEvent) {
        guard event.name == "client.channel.typing_v2", case .object(let fields) = event.payload,
              let channel = fields["channel_id"]?.integer, channel > 0 else { return nil }
        channelID = channel
        users = fields.reduce(into: [:]) { result, field in
            guard let thread = Int64(field.key), thread >= 0, case .array(let ids) = field.value else { return }
            let valid = ids.compactMap(\.integer).filter { $0 > 0 }
            if !valid.isEmpty { result[thread] = valid }
        }
    }

    func others(inThread thread: Int64, excluding owner: Int64?) -> [Int64] {
        var seen = Set<Int64>()
        return (users[thread] ?? []).filter { $0 != owner && seen.insert($0).inserted }
    }
}

/// Reports local typing with the official client's timing: start on the first edit,
/// repeat every ten seconds while editing continues, and clear after ten idle seconds.
/// Restoring a draft or switching conversations is not typing.
@MainActor
final class ChatTypingReporter {
    enum Signal: Equatable { case typing(thread: Int64), clear }
    private let interval: TimeInterval
    /// Returns false when the server has not placed this connection in the conversation.
    private let send: (Signal) -> Bool
    private var known: (channel: Int64, thread: Int64, text: String)?
    private var lastEdit = Date.distantPast
    private var timer: Task<Void, Never>?

    init(interval: TimeInterval = 10, send: @escaping (Signal) -> Bool) { self.interval = interval; self.send = send }
    deinit { timer?.cancel() }

    /// Forget earlier edits and remember the draft now on screen.
    func open(channel: Int64?, thread: Int64 = 0, draft: String) {
        stop()
        known = channel.map { ($0, thread, draft) }
    }

    func edited(channel: Int64, thread: Int64 = 0, text: String, focused: Bool) {
        guard let known, known.channel == channel, known.thread == thread else { return open(channel: channel, thread: thread, draft: text) }
        guard known.text != text else { return }
        self.known = (channel, thread, text)
        guard focused, !text.isEmpty else { return stop() }
        lastEdit = Date()
        guard timer == nil, send(.typing(thread: thread)) else { return }
        timer = Task { [weak self, interval] in
            while true {
                do { try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000)) } catch { return }
                guard let self else { return }
                guard Date().timeIntervalSince(self.lastEdit) < interval, self.send(.typing(thread: thread)) else { return self.stop() }
            }
        }
    }

    func stop() {
        guard let timer else { return }
        timer.cancel()
        self.timer = nil
        _ = send(.clear)
    }
}
