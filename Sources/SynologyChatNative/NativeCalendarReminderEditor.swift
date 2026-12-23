import SwiftUI

struct NativeCalendarReminderEditor: View {
    @Binding var reminders: [ChatCalendarReminder]
    let start: Date
    var taskReference: ChatCalendarReminder.Reference?
    var canAdd = true
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("Reminders").font(.nativeHeading)
                Spacer()
                Button("Add reminder") {
                    reminders.append(.init(reference:taskReference ?? .start,date:start.addingTimeInterval(-600)))
                }.disabled(!canAdd)
            }
            if reminders.isEmpty { Text("None").foregroundColor(NativeChatColors.muted) }
            ForEach($reminders) { $reminder in
                NativeCalendarReminderRow(reminder:$reminder,forTask:taskReference != nil) { reminders.removeAll { $0.id == reminder.id } }
            }
            if !reminders.isEmpty {
                Text("Calendar delivers these reminders using your Calendar notification settings.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}

private struct NativeCalendarReminderRow: View {
    @Binding var reminder: ChatCalendarReminder
    let forTask: Bool
    let remove: () -> Void
    @State private var amountText = "10"
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Picker("Reminder",selection:$reminder.kind) {
                    ForEach(ChatCalendarReminder.Kind.allCases) {
                        Text(forTask && $0 == .relative ? "Relative to task" : $0.title).tag($0)
                    }
                }
                Button(action:remove) { Image(systemName:"minus.circle").accessibilityLabel("Remove reminder") }.buttonStyle(.borderless)
            }
            if reminder.kind == .relative {
                HStack {
                    TextField("Reminder amount",text:$amountText).frame(width:90)
                        .onAppear { amountText = String(reminder.amount) }
                        .onChange(of:amountText) { reminder.amount = ChatCalendarReminder.nonnegativeInteger($0) ?? -1 }
                    Picker("Reminder unit",selection:$reminder.unit) {
                        ForEach(ChatCalendarReminder.Unit.allCases) { Text($0.title).tag($0) }
                    }.labelsHidden()
                    Picker("Before or after",selection:$reminder.direction) {
                        ForEach(ChatCalendarReminder.Direction.allCases) { Text($0.title).tag($0) }
                    }.labelsHidden()
                }
                Picker("Relative to",selection:$reminder.reference) {
                    ForEach(ChatCalendarReminder.Reference.allCases) {
                        Text(forTask ? ($0 == .start ? "Task start" : "Task due") : $0.title).tag($0)
                    }
                }
            } else {
                DatePicker("Reminder date",selection:$reminder.date,displayedComponents:[.date,.hourAndMinute])
            }
            if (try? reminder.parameters()) == nil {
                Text("Enter a valid reminder date or a whole number of minutes, hours, days or weeks.").font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true)
            }
        }.padding(12).background(RoundedRectangle(cornerRadius:10).fill(NativeChatColors.surface))
    }
}
