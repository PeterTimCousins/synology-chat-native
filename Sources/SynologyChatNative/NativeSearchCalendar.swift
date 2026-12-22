import AppKit
import SwiftUI

/// Browsing the calendar keeps the search token intact until a day is chosen.
struct NativeSearchCalendar: View {
    @State private var day: Date
    private let range: ClosedRange<Date>
    let choose: (Date) -> Void
    let cancel: () -> Void

    init(day: Date, choose: @escaping (Date) -> Void, cancel: @escaping () -> Void) {
        let range = Self.dateRange()
        self.range = range
        _day = State(initialValue: min(max(day, range.lowerBound), range.upperBound))
        self.choose = choose
        self.cancel = cancel
    }

    static func dateRange(today: Date = Date(), calendar: Calendar = ChatSearchFilters.localCalendar) -> ClosedRange<Date> {
        let first = calendar.date(from: DateComponents(year: 1970, month: 1, day: 1))!
        let last = calendar.startOfDay(for: calendar.date(byAdding: .year, value: 100, to: today)!)
        return first...last
    }

    var body: some View {
        VStack {
            NativeSearchDayPicker(day: $day, range: range, choose: choose, cancel: cancel).fixedSize()
            Button("Use date") { choose(day) }
        }.padding(12)
    }
}

struct NativeSearchDayPicker: NSViewRepresentable {
    @Binding var day: Date
    let range: ClosedRange<Date>
    let choose: (Date) -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> Picker {
        let picker = Picker()
        picker.datePickerStyle = .clockAndCalendar
        picker.datePickerElements = .yearMonthDay
        var calendar = ChatSearchFilters.localCalendar
        calendar.locale = .current
        calendar.firstWeekday = Calendar.current.firstWeekday
        picker.calendar = calendar
        picker.timeZone = calendar.timeZone
        picker.minDate = range.lowerBound
        picker.maxDate = range.upperBound
        picker.target = picker
        picker.action = #selector(Picker.selectedDay(_:))
        picker.setAccessibilityLabel(NativeLocalizedStrings.text("Search date"))
        picker.sizeToFit()
        return picker
    }

    func updateNSView(_ picker: Picker, context: Context) {
        picker.highlight = { day = $0 }
        picker.choose = choose
        picker.cancel = cancel
        if !ChatSearchFilters.localCalendar.isDate(picker.dateValue, inSameDayAs: day) {
            picker.dateValue = day
        }
    }

    static func dismantleNSView(_ picker: Picker, coordinator: ()) {
        picker.target = nil
        picker.action = nil
        picker.highlight = nil
        picker.choose = nil
        picker.cancel = nil
    }

    final class Picker: NSDatePicker {
        var highlight: ((Date) -> Void)?
        var choose: ((Date) -> Void)?
        var cancel: (() -> Void)?
        private var navigating = false

        @objc func selectedDay(_ sender: Any?) {
            if navigating { highlight?(dateValue) } else { choose?(dateValue) }
        }

        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                switch event.keyCode {
                case 36, 76, 48: choose?(dateValue); return
                case 53: cancel?(); return
                default: break
                }
            }
            // AppKit moves the highlighted day with arrows before it sends
            // its control action. The Use date button must see that day too.
            let previous = dateValue
            navigating = true
            defer { navigating = false }
            super.keyDown(with: event)
            if dateValue != previous { highlight?(dateValue) }
        }
    }
}
