import SwiftUI

/// The closing time of a poll that has one, worded for where the poll stands now.
struct ChatPollClosing: Equatable {
    /// An author can close voting before the time that was set.
    enum State { case open, closed, closedEarly }
    let date: Date
    let state: State

    init?(_ poll: ChatPoll, at now: Date) {
        let time = poll.options.expire_at
        guard poll.state != "delete", ChatReminderTime.valid(time.rounded(.down)), time > 0 else { return nil }
        date = Date(timeIntervalSince1970: time / 1000)
        state = poll.isOpen(at: now) ? .open : date <= now ? .closed : .closedEarly
    }

    func label(_ time: String) -> String {
        switch state {
        case .open: return NativeLocalizedStrings.object("Closes %@", time)
        case .closed: return NativeLocalizedStrings.object("Closed %@", time)
        case .closedEarly: return NativeLocalizedStrings.object("Closing date: %@", time)
        }
    }
}

struct NativePollClosingLabel: View {
    let poll: ChatPoll
    @ObservedObject var model: NativeChatPreviewModel

    var body: some View {
        if let closing = ChatPollClosing(poll, at: model.scheduleNow) {
            let exact = closing.label(model.formattedDate(closing.date, includingSeconds: true))
            Text(verbatim: closing.label(model.formattedDate(closing.date)))
                .help(exact).accessibilityLabel(Text(verbatim: exact))
        }
    }
}

/// A poll outside its conversation: where it stands, and a way to open it. Voting happens in the poll.
struct NativePollSummary: View {
    let post: ChatPost
    let poll: ChatPoll
    @ObservedObject var model: NativeChatPreviewModel
    var offersOpening = true
    var showInConversation: (() -> Void)? = nil
    var closeList: (() -> Void)? = nil
    @State private var showing = false
    /// Search keeps the row it was given, so votes made after that arrive here.
    @State private var latest: ChatPost?

    var body: some View {
        Group {
            if latest?.isDeletedPoll == true {
                Text("This poll is no longer available.").font(.callout).foregroundColor(NativeChatColors.muted)
            } else { summary(latest?.props?.vote ?? poll) }
        }
        .onReceive(model.collectionChanges) { change in
            guard change.accountGeneration == model.accountGeneration, change.postID == post.id, change.channelID == post.channel_id,
                  case .updated(let fresh) = change.state else { return }
            latest = fresh
        }
        .onChange(of: poll) { _ in latest = nil }
        .onDisappear { showing = false }
        .sheet(isPresented: $showing) { NativePollView(model: model, post: post, didJumpToSource: closeList) }
    }

    private func summary(_ poll: ChatPoll) -> some View {
        let open = model.pollIsOpen(poll)
        let results = poll.results(at: model.scheduleNow)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(open ? "Poll" : "Poll results", systemImage: "chart.bar.xaxis").font(.caption.weight(.semibold)).foregroundColor(NativeChatColors.accent)
                Spacer()
                if poll.options.anonymous { Text("Anonymous") }
                NativePollClosingLabel(poll: poll, model: model)
            }.font(.caption).foregroundColor(NativeChatColors.muted)
            ForEach(results.prefix(3)) { result in
                VStack(alignment: .leading, spacing: 5) {
                    NativePollResultRow(result: result, lineLimit: 2).font(.callout)
                    NativePollBar(count: result.choice.count, maximum: NativePollBar.maximum(of: poll))
                }
            }
            if results.count > 3 {
                Text(verbatim: NativeLocalizedStrings.count("%lld more options", Int64(results.count - 3)))
                    .font(.caption).foregroundColor(NativeChatColors.muted)
            }
            HStack {
                Text(verbatim: poll.totalLabel).font(.caption).foregroundColor(NativeChatColors.muted)
                Spacer()
                if offersOpening {
                    if model.canReadPoll(post) {
                        Button(open ? "Vote & results" : "View results") { showing = true }
                    } else if let showInConversation {
                        Button("Open poll in conversation", action: showInConversation).disabled(model.isEditingMessage)
                    }
                }
            }.buttonStyle(NativeToolbarButtonStyle())
        }
        .padding(12).frame(maxWidth: 480, alignment: .leading)
        .background(NativeChatColors.elevated.opacity(0.6)).clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: poll.options.expire_at) { if poll.options.expire_at > 0 { await model.loadPollClockIfNeeded() } }
    }
}
