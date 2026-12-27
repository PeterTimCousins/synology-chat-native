import AppKit
import Combine
import SwiftUI

/// Why alerts are held back right now, and until when.
struct ChatSnoozeStatus: Equatable {
    /// nil when quiet hours are on but their end cannot be worked out.
    var until: Date?
    /// A one-off pause can be resumed early; daily quiet hours stay in force.
    let temporary: Bool
    let quietHours: Bool
}

extension ChatNotificationPreferences {
    private var quietHoursOnly: Self { var value = self; value.snooze = nil; return value }

    private func nextTime(_ seconds: Int?, after date: Date, timeZone: TimeZone?) -> Date? {
        guard let timeZone, let seconds, (0..<86400).contains(seconds) else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        return calendar.nextDate(after: date, matching: DateComponents(hour: seconds / 3600, minute: seconds % 3600 / 60, second: seconds % 60),
                                 matchingPolicy: .nextTime)
    }

    func snoozeStatus(at date: Date, timeZone: TimeZone?) -> ChatSnoozeStatus? {
        guard pausesAlerts(at: date, timeZone: timeZone) else { return nil }
        let pause = Date(timeIntervalSince1970: Double(snooze ?? 0) / 1000)
        // A pause that runs into quiet hours really ends with them.
        var end: Date? = max(date, pause)
        if let pauseEnd = end, quietHoursOnly.pausesAlerts(at: pauseEnd, timeZone: timeZone) {
            // An incomplete schedule holds alerts without a known end.
            end = snooze_schedule_start == nil || snooze_schedule_start == snooze_schedule_end
                ? nil : nextTime(snooze_schedule_end, after: pauseEnd, timeZone: timeZone)
        }
        return .init(until: end, temporary: pause > date, quietHours: quietHoursOnly.pausesAlerts(at: date, timeZone: timeZone))
    }

    /// The next moment the answer can change on its own.
    func nextSnoozeChange(after date: Date, timeZone: TimeZone?) -> Date? {
        var moments = [Date(timeIntervalSince1970: Double(snooze ?? 0) / 1000)]
        if snooze_schedule_enable == true {
            moments += [snooze_schedule_start, snooze_schedule_end].compactMap { nextTime($0, after: date, timeZone: timeZone) }
        }
        return moments.filter { $0 > date }.min()
    }
}

/// The account's pause state as last read from the server, kept current on this Mac.
@MainActor final class NativeSnoozeState: ObservableObject {
    nonisolated static let menuMinutes = [20, 60, 120, 240, 480, 1440]
    nonisolated static let menuBarMinutes = [20, 60, 240]
    @Published private(set) var status: ChatSnoozeStatus?
    @Published fileprivate(set) var changing = false
    /// Why the last quick change failed. Cleared by the next one or by opening the preferences.
    @Published fileprivate(set) var failure: String?
    private var preferences: ChatNotificationPreferences?
    private var clock = ChatServerClock(offset: 0)
    /// The difference between the two clocks as last read.
    var lastClock: ChatServerClock? { preferences == nil ? nil : clock }
    private var timeZone: TimeZone?
    private var timer: Timer?
    private(set) var revision = 0
    fileprivate var refreshTask: Task<Void, Never>?

    func reset() {
        refreshTask?.cancel(); refreshTask = nil
        timer?.invalidate(); timer = nil
        revision += 1
        preferences = nil; timeZone = nil; clock = .init(offset: 0)
        status = nil; changing = false; failure = nil
    }
    func update(_ preferences: ChatNotificationPreferences, clock: ChatServerClock, timeZone: TimeZone?) {
        revision += 1
        self.preferences = preferences; self.clock = clock; self.timeZone = timeZone
        evaluate()
    }
    func update(_ snapshot: ChatNotificationSettingsSnapshot) {
        let value = snapshot.settings
        failure = nil
        update(.init(notification_showmessage: value.notification_showmessage, notification_browser_active: value.notification_browser_active,
                     notification_mute: value.notification_mute, snooze: value.snooze, snooze_schedule_enable: value.snooze_schedule_enable,
                     snooze_schedule_start: value.snooze_schedule_start, snooze_schedule_end: value.snooze_schedule_end),
               clock: snapshot.clock, timeZone: snapshot.timeZone)
    }
    func update(timeZone: TimeZone?) {
        guard timeZone != self.timeZone else { return }
        self.timeZone = timeZone; evaluate()
    }
    /// What was last known, for when the server cannot be asked.
    func pausesAlerts(now: Date = Date()) -> Bool {
        preferences?.pausesAlerts(at: clock.date(now: now), timeZone: timeZone) == true
    }
    func evaluate(now: Date = Date()) {
        timer?.invalidate(); timer = nil
        guard let preferences else { return }
        let serverNow = clock.date(now: now)
        var next = preferences.snoozeStatus(at: serverNow, timeZone: timeZone)
        if let until = next?.until { next?.until = until.addingTimeInterval(-clock.offset) }
        if next != status { status = next }
        guard let change = preferences.nextSnoozeChange(after: serverNow, timeZone: timeZone) else { return }
        // Checking at least every five minutes also covers sleep and clock changes.
        let timer = Timer(timeInterval: min(300, max(0.1, change.timeIntervalSince(serverNow) + 0.1)), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    deinit { timer?.invalidate() }
}

extension NativeChatPreviewModel {
    var canChangeSnooze: Bool { connected && !snooze.changing && !notificationPreferencesBusy }

    /// Several events can report one change, so read once after they settle.
    func refreshSnooze() {
        guard connected else { return }
        snooze.refreshTask?.cancel()
        snooze.refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
                guard let revision = self?.snooze.revision, let read = try await self?.readSnoozePreferences() else { return }
                // A change made here while this was loading is newer.
                guard let self, self.snooze.revision == revision, !self.snooze.changing else { return }
                self.snooze.update(read.preferences, clock: read.clock, timeZone: read.timeZone)
            } catch { } // Keep the last known state; the next event or reconnect reads again.
        }
    }

    /// Zero minutes resumes. Reads the account first, so nothing newer is replaced.
    func pauseNotifications(minutes: Int) async {
        guard canChangeSnooze else { return }
        let epoch = accountGeneration
        snooze.changing = true; snooze.failure = nil
        defer { if epoch == accountGeneration { snooze.changing = false } }
        do {
            let current = try await loadNotificationSettings()
            if minutes == 0 && current.settings.snooze == 0 { return }
            _ = try await setNotificationSnooze(minutes: minutes, original: current)
        } catch {
            guard epoch == accountGeneration, !(error is CancellationError) else { return }
            let message = (error as? ChatPreferenceUpdateFailure)?.message ?? NativeLocalizedStrings.text("Could not change the notification pause. Try again.")
            snooze.failure = message
            self.error = message
            refreshSnooze()
        }
    }

    func snoozeDescription(_ status: ChatSnoozeStatus, now: Date = Date()) -> String {
        guard let until = status.until else { return NativeLocalizedStrings.text("Notifications are paused") }
        let time = formattedDate(until, timeOnly: Calendar.current.isDate(until, inSameDayAs: now))
        return NativeLocalizedStrings.object(status.temporary ? "Notifications paused until %@" : "Quiet hours until %@", time)
    }

    static func snoozeDuration(_ minutes: Int) -> String {
        minutes < 60 ? NativeLocalizedStrings.count("%lld minutes", Int64(minutes)) : NativeLocalizedStrings.count("%lld hours", Int64(minutes / 60))
    }
}

/// The bell beside the account: shows a pause at a glance and changes it in one click.
struct NativeSnoozeMenu: View {
    @ObservedObject var model: NativeChatPreviewModel
    @ObservedObject var snooze: NativeSnoozeState
    let openPreferences: () -> Void

    private var off: Bool { !model.notificationsEnabled || model.notificationsBlocked }
    private var title: String {
        snooze.status.map { model.snoozeDescription($0) } ?? NativeLocalizedStrings.text(off ? "Notifications are off in Chat Native" : "Pause notifications")
    }

    var body: some View {
        Menu {
            if let failure = snooze.failure { Text(verbatim: failure); Divider() }
            if let status = snooze.status { Text(verbatim: model.snoozeDescription(status)) }
            if !model.notificationsEnabled {
                Text("Notifications are off in Chat Native")
                Button("Turn on notifications") { Task { await model.toggleNotifications() } }.disabled(!model.connected)
                Divider()
            }
            if model.notificationsBlocked { Button("macOS is blocking notifications…") { NativeNotificationPermission.openSystemSettings() }; Divider() }
            if snooze.status?.temporary == true { Button("Resume now") { change(0) }.disabled(!model.canChangeSnooze) }
            Section("Pause notifications for") {
                ForEach(NativeSnoozeState.menuMinutes, id: \.self) { minutes in
                    Button { change(minutes) } label: { Text(verbatim: NativeChatPreviewModel.snoozeDuration(minutes)) }
                }
            }.disabled(!model.canChangeSnooze)
            Divider()
            Button("Notification preferences…", action: openPreferences).disabled(!model.connected)
        } label: {
            Label { Text(verbatim: title) } icon: { Image(systemName: snooze.status != nil ? "bell.slash.fill" : off ? "bell.slash" : "bell") }
                .labelStyle(.iconOnly).frame(width: 24, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .tint(snooze.status == nil ? NativeChatColors.muted : NativeChatColors.warning)
        .help(title).accessibilityLabel(Text(verbatim: title))
    }
    private func change(_ minutes: Int) { Task { await model.pauseNotifications(minutes: minutes) } }
}

/// The same quick pause in the menu bar, for when the window is closed.
@MainActor final class NativeMenuBarSnooze: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private let model: NativeChatPreviewModel
    private var observation: AnyCancellable?
    init(model: NativeChatPreviewModel) { self.model = model }

    func observe(_ changed: @escaping (String?) -> Void) {
        observation = model.snooze.$status.removeDuplicates().sink { [weak self] status in
            changed(status.flatMap { self?.model.snoozeDescription($0) })
        }
    }
    func makeItem() -> NSMenuItem {
        let item = NSMenuItem(title: NativeLocalizedStrings.text("Pause notifications"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title)
        menu.delegate = self; item.submenu = menu
        menuNeedsUpdate(menu)
        return item
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let notes = [model.snooze.failure, model.snooze.status.map { model.snoozeDescription($0) }].compactMap { $0 }
        for note in notes { menu.addItem(withTitle: note, action: nil, keyEquivalent: "") }
        if !notes.isEmpty { menu.addItem(.separator()) }
        for minutes in NativeSnoozeState.menuBarMinutes { add(NativeChatPreviewModel.snoozeDuration(minutes), minutes, to: menu) }
        if model.snooze.status?.temporary == true {
            menu.addItem(.separator())
            add(NativeLocalizedStrings.text("Resume now"), 0, to: menu)
        }
    }
    private func add(_ title: String, _ minutes: Int, to menu: NSMenu) {
        let entry = menu.addItem(withTitle: title, action: #selector(change(_:)), keyEquivalent: "")
        entry.target = self; entry.tag = minutes
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { menuItem.action != #selector(change(_:)) || model.canChangeSnooze }
    @objc private func change(_ sender: NSMenuItem) {
        let minutes = sender.tag
        Task { await model.pauseNotifications(minutes: minutes) }
    }
}
