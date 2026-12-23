import SwiftUI

struct NativeCalendarRecurrenceEditor: View {
    @Binding var value: ChatCalendarRecurrence
    let start: Date
    let cutoffStart: Date
    @Environment(\.timeZone) private var timeZone
    @State private var intervalText = "1"
    @State private var countText = "1"
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Picker("Repeat",selection:$value.frequency) {
                ForEach(ChatCalendarRecurrence.Frequency.allCases) { Text($0.title).tag($0) }
            }.onChange(of:value.frequency) { frequency in
                if frequency == .week,value.weekdays.isEmpty {
                    var calendar = Calendar(identifier:.gregorian);calendar.timeZone = timeZone
                    value.weekdays = [ChatCalendarRecurrence.Weekday.allCases[calendar.component(.weekday,from:start)-1]]
                }
            }
            if value.frequency != .none {
                HStack {
                    Text("Repeat every")
                    TextField("Recurrence interval",text:$intervalText).frame(width:90)
                        .onAppear { intervalText = String(value.interval) }
                        .onChange(of:intervalText) { value.interval = ChatCalendarRecurrence.positiveInteger($0) ?? 0 }
                    Text(period)
                }
                if value.frequency == .week {
                    LazyVGrid(columns:Array(repeating:GridItem(.flexible(),alignment:.leading),count:3),alignment:.leading) {
                        ForEach(ChatCalendarRecurrence.Weekday.allCases) { day in
                            Toggle(day.rawValue,isOn:Binding(get:{ value.weekdays.contains(day) },set:{ selected in
                                if selected { value.weekdays.insert(day) } else { value.weekdays.remove(day) }
                            }))
                        }
                    }
                    Picker("Week starts on",selection:$value.weekStart) {
                        ForEach([ChatCalendarRecurrence.Weekday.sunday,.monday,.saturday]) { Text($0.rawValue).tag($0) }
                    }
                    if value.weekdays.isEmpty { Text("Choose at least one weekday.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                }
                if value.frequency == .month {
                    Picker("Monthly pattern",selection:$value.monthOption) {
                        ForEach(ChatCalendarRecurrence.MonthOption.allCases) { Text($0.title).tag($0) }
                    }
                }
                Picker("Repeating ends",selection:$value.ending) {
                    ForEach(ChatCalendarRecurrence.Ending.allCases) { Text($0.title).tag($0) }
                }
                if value.ending == .count {
                    TextField("Number of occurrences",text:$countText)
                        .onAppear { countText = String(value.count) }
                        .onChange(of:countText) { value.count = ChatCalendarRecurrence.positiveInteger($0) ?? 0 }
                }
                if value.ending == .date {
                    DatePicker("Last recurrence cutoff",selection:$value.until,displayedComponents:[.date,.hourAndMinute])
                    if value.until < cutoffStart { Text("The recurrence cutoff must not be before the event starts.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                }
                if value.interval <= 0 || (value.ending == .count && value.count <= 0) {
                    Text("Use a positive interval and occurrence count.").font(.nativeDetail).foregroundColor(NativeChatColors.warning)
                }
            }
        }
    }
    private var period: String {
        switch value.frequency { case .none:return "";case .day:return value.interval == 1 ? "day" : "days";case .week:return value.interval == 1 ? "week" : "weeks";case .month:return value.interval == 1 ? "month" : "months";case .year:return value.interval == 1 ? "year" : "years" }
    }
}
