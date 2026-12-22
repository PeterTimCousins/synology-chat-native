import SwiftUI

/// Marks the first unread message. It shares one line with the date when a new day also starts there.
struct NativeTimelineNewMessagesDivider: View {
    /// Where an unread conversation opens: enough of the earlier messages stays above the line to give context.
    static let openingInset: CGFloat = 80
    /// The line sits in the same row but above the message, which the standard reader measures by itself.
    static let messageInset: CGFloat = openingInset + 40
    private static let spacing = NativeTimelineDayDivider.spacing
    let date: String?
    private var label: String {
        let title = NativeLocalizedStrings.text("New messages")
        return date.map { $0 + " · " + title } ?? title
    }
    var body: some View {
        HStack(spacing: 12) {
            NativeDividerLabel(title: label, size: NativeChatMetrics.detail, color: NativeChatColors.unread).fixedSize()
            NativeChatColors.unread.opacity(0.5).frame(height: 1)
        }.frame(height: 24).padding(.vertical, Self.spacing).padding(.horizontal, 8)
    }
}

struct NativeTimelineDayDivider: View {
    /// Above and below the label. The new-messages line has the same shape and height.
    static let spacing: CGFloat = 8
    static let height: CGFloat = 40
    let label: String
    var body: some View {
        HStack(spacing: 12) {
            Text(label).font(.system(size: NativeChatMetrics.interface, weight: .semibold))
                .foregroundColor(NativeChatColors.text).fixedSize()
            NativeChatColors.separator.frame(height: 1)
        }.frame(height: Self.height - 2 * Self.spacing).padding(.vertical, Self.spacing).padding(.horizontal, 8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Messages from " + label)
            .accessibilityAddTraits(.isHeader)
    }
}

extension NativeChatPreviewModel {
    /// The day as people say it. Older days keep the date format of the account.
    func dayLabel(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return NativeLocalizedStrings.text("Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return NativeLocalizedStrings.text("Yesterday") }
        return formattedDate(date, dateOnly: true)
    }
}

/// A day heading that is still right after midnight.
struct NativeTimelineDayHeading: View {
    let date: Date
    let model: NativeChatPreviewModel
    @State private var now = Date()
    var body: some View {
        NativeTimelineDayDivider(label: model.dayLabel(date, now: now))
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in now = Date() }
    }
}
