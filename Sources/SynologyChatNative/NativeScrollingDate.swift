import SwiftUI

/// The day of the first visible message. It publishes only when that day changes, so scrolling
/// does not redraw the conversation.
@MainActor final class NativeScrollingDate: ObservableObject {
    struct Day: Equatable {
        let reader: UUID
        let start: Date
        /// The message below the day's own divider, so that both show the same text.
        let date: Date
        static func == (left: Day, right: Day) -> Bool { left.reader == right.reader && left.start == right.start }
    }
    @Published private(set) var day: Day?
#if DEBUG
    static weak var latest: NativeScrollingDate?
#endif
    private struct Row: Equatable { let id: Int64, first: Int64?, count: Int, reader: UUID, line: Int64? }
    private var row: Row?
    private var rowDay: Day?
    private var rowHasLine = false

    /// `messageTop` is the distance from the top of the view to the message, below any line above it.
    func show(_ postID: Int64?, messageTop: @autoclosure () -> CGFloat, model: NativeChatPreviewModel, reader: UUID) {
#if DEBUG
        Self.latest = self
#endif
        guard let postID, reader == model.historyViewportToken else { return publish(nil) }
        let current = Row(id: postID, first: model.posts.first?.id, count: model.posts.count, reader: reader, line: model.newMessagesPostID)
        if row != current { find(current, in: model.timelinePosts(inThread: false)) }
        // The date line, or the line above new messages, is still in view and stands in the same place.
        publish(rowHasLine && messageTop() > NativeTimelineDayDivider.spacing ? nil : rowDay)
    }

    private func find(_ current: Row, in posts: [ChatPost]) {
        row = current; rowDay = nil; rowHasLine = false
        guard let index = posts.firstIndex(where: { $0.id == current.id }) else { return }
        let start = Calendar.current.startOfDay(for: posts[index].date)
        var opening = index
        while opening > 0, Calendar.current.isDate(posts[opening - 1].date, inSameDayAs: start) { opening -= 1 }
        rowDay = Day(reader: current.reader, start: start, date: posts[opening].date)
        rowHasLine = opening == index || current.line == current.id
    }

    private func publish(_ value: Day?) { if day != value { day = value } }
}

/// Small enough to leave the message below it readable. The dividers already tell VoiceOver the date.
struct NativeScrollingDateLabel: View {
    @ObservedObject var date: NativeScrollingDate
    @ObservedObject var model: NativeChatPreviewModel
    var body: some View {
        if let day = date.day, day.reader == model.historyViewportToken, !model.posts.isEmpty {
            Text(verbatim: model.dayLabel(day.date)).font(.system(size: 11, weight: .semibold))
                .foregroundColor(NativeChatColors.muted).fixedSize()
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(NativeChatColors.surface, in: Capsule())
                .overlay(Capsule().stroke(NativeChatColors.separator))
                .padding(.top, 4)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
