import SwiftUI

struct NativeCalendarEventView: View {
    @ObservedObject var model: NativeChatPreviewModel
    let post: ChatPost
    let detected: ChatDateLinks.Selection
    init(model: NativeChatPreviewModel, post: ChatPost, detected: ChatDateLinks.Selection) {
        self.model = model
        self.post = post
        self.detected = detected
    }
    @Environment(\.dismiss) private var dismiss
    @State private var kind: ChatCalendar.Kind = .event
    @State private var options: NativeCalendarSnapshot?
    @State private var draft = ChatCalendarDraft(calendarID: "", title: "", start: Date(), end: Date(), allDay: false, timeZoneID: TimeZone.current.identifier)
    @State private var taskOptions: NativeCalendarSnapshot?
    @State private var taskDraft = ChatCalendarTaskDraft(listID:"",title:"",timeZoneID:TimeZone.current.identifier)
    @State private var task: Task<Void, Never>?
    @State private var busy = false
    @State private var error: String?
    @State private var created = false
    @State private var epoch = -1
    @State private var checkedCalendarOperation: UUID?
    @State private var includeSharedCalendars = false
    @State private var reviewedSharedCalendarID:String?
    @State private var reviewedInvitationDraft:ChatCalendarDraft?
    @State private var pendingInviteeEmail = ""
    /// The forms as they were filled in from the message.
    @State private var loadedDraft:ChatCalendarDraft?
    @State private var loadedTaskDraft:ChatCalendarTaskDraft?
    private var unfinishedWork:NativeUnfinishedWork? {
        guard !created else { return nil }
        if busy,(kind == .event ? options : taskOptions) != nil { return .submission }
        let changed = loadedDraft.map { $0 != draft } == true || loadedTaskDraft.map { $0 != taskDraft } == true
        return changed || !pendingInviteeEmail.isEmpty ? .form : nil
    }
    #if DEBUG
    private var fixedRenderFixture = false
    static func fixture(model:NativeChatPreviewModel,post:ChatPost,detected:ChatDateLinks.Selection,options:NativeCalendarSnapshot,draft:ChatCalendarDraft,reviewed:Bool,invitationsReviewed:Bool = false,pendingEmail:String = "")->Self {
        var view = Self(model:model,post:post,detected:detected)
        view.fixedRenderFixture = true
        view._options = State(initialValue:options);view._draft = State(initialValue:draft)
        view._includeSharedCalendars = State(initialValue:true)
        view._reviewedSharedCalendarID = State(initialValue:reviewed ? draft.calendarID : nil)
        view._reviewedInvitationDraft = State(initialValue:invitationsReviewed ? draft : nil)
        view._pendingInviteeEmail = State(initialValue:pendingEmail)
        return view
    }
    #endif
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(kind == .event ? "Create Calendar event" : "Create Calendar task").nativeDialogTitle()
                Spacer()
                Button(created ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            NativeWaitingNotificationNotice(model:model).padding(.horizontal,-20)
            if !created {
                Picker("Calendar item",selection:$kind) {
                    Text("Event").tag(ChatCalendar.Kind.event)
                    Text("Task").tag(ChatCalendar.Kind.todo)
                }.pickerStyle(.segmented).onChange(of:kind) { _ in
                    error = nil
                    if (kind == .event ? options : taskOptions) == nil { loadIfAvailable() }
                }
            }
            if !created,model.calendarRecoveryError == nil,busy || model.pendingCalendarCreation(for:post) == nil {
                HStack {
                    if kind == .event {
                        Toggle("Show shared and other writable calendars",isOn:$includeSharedCalendars)
                            .onChange(of:includeSharedCalendars) { _ in load(preservingDraft:true) }
                    }
                    Spacer()
                    Button("Refresh") {
                        if kind == .event { load(preservingDraft:true) }
                        else { loadTask() }
                    }.accessibilityLabel(kind == .event ? "Refresh calendars and invitees" : "Refresh task lists")
                }
            }
            if created {
                Label(kind == .event ? "Event saved in Synology Calendar" : "Task saved in Synology Calendar",
                      systemImage: "checkmark.circle.fill").foregroundColor(NativeChatColors.success)
                Text(kind == .event ? draft.title : taskDraft.title).textSelection(.enabled)
            } else if let recoveryError = model.calendarRecoveryError {
                Text(recoveryError).foregroundColor(NativeChatColors.warning)
                Button("Refresh saved requests") { model.refreshCalendarCreationRecovery();loadIfAvailable() }
            } else if !busy,let pending = model.pendingCalendarCreation(for: post) {
                Text("A previous Calendar request from this message could not be confirmed. Check the event or task and any invitations in Synology Calendar before creating another item.").fixedSize(horizontal: false, vertical: true)
                Toggle("I checked the result in Synology Calendar", isOn: Binding(get: { checkedCalendarOperation == pending.operationID }, set: { checkedCalendarOperation = $0 ? pending.operationID : nil }))
                Button("Clear saved request after review") {
                    do {
                        try model.acknowledgeCalendarCreation(for: post, reviewed: pending, expectedGeneration: epoch)
                        checkedCalendarOperation = nil; options = nil; taskOptions = nil; loadIfAvailable()
                    } catch { self.error = error.localizedDescription }
                }.disabled(checkedCalendarOperation != pending.operationID || busy || model.calendarBusy)
                Text("Clearing the local request record keeps existing items in Calendar. Review the details before creating another item.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
            } else if kind == .todo {
                if let taskOptions { taskForm(taskOptions) }
            } else if let options {
                ScrollView {
                VStack(alignment:.leading,spacing:16) {
                TextField("Event title", text: $draft.title).accessibilityLabel("Event title")
                Picker("Calendar",selection:$draft.calendarID) {
                    ForEach(options.calendars) { calendar in
                        Text(calendar.cal_displayname + (options.reviewRequiredCalendarIDs.contains(calendar.id) ? " · " + calendar.original_ug_name : "")).tag(calendar.id)
                    }
                }.onChange(of:draft.calendarID) { _ in reviewedSharedCalendarID = nil }
                if options.reviewRequiredCalendarIDs.contains(draft.calendarID) {
                    Text("This calendar is shared, publicly available, or could not be verified as private. People with access may see the event and receive Calendar notifications.").font(.nativeInterface).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true)
                    Toggle("I reviewed this calendar's visibility",isOn:Binding(get:{ reviewedSharedCalendarID == draft.calendarID },set:{ reviewedSharedCalendarID = $0 ? draft.calendarID : nil }))
                }
                Toggle("All day", isOn: Binding(get: { draft.allDay }, set: { draft.setAllDay($0) }))
                DatePicker("Starts", selection: Binding(get: { draft.start }, set: { draft.moveStart(to: $0) }), displayedComponents: draft.allDay ? [.date] : [.date, .hourAndMinute])
                DatePicker(draft.allDay ? "Last day" : "Ends", selection: $draft.end, displayedComponents: draft.allDay ? [.date] : [.date, .hourAndMinute])
                Picker("Time zone", selection: $draft.timeZoneID) { ForEach(Array(Set(TimeZone.knownTimeZoneIdentifiers + [draft.timeZoneID])).sorted(), id: \.self) { Text($0).tag($0) } }
                TextField("Location",text:$draft.location).accessibilityLabel("Event location")
                Text("Notes").font(.nativeHeading)
                NativePurposeEditor(text:$draft.notes,label:NativeLocalizedStrings.text("Event notes"),inset:.zero).frame(height:80).background(Color(nsColor:.textBackgroundColor))
                NativeCalendarAttendeeEditor(attendees:$draft.attendees,people:options.invitees,email:$pendingInviteeEmail)
                if !draft.attendees.isEmpty {
                    Toggle("I reviewed the invitees and event details",isOn:Binding(get:{ reviewedInvitationDraft == draft },set:{ reviewedInvitationDraft = $0 ? draft : nil }))
                }
                NativeCalendarRecurrenceEditor(value:$draft.recurrence,start:draft.start,cutoffStart:recurrenceStart)
                NativeCalendarReminderEditor(reminders:$draft.reminders,start:draft.start)
                Text(!draft.attendees.isEmpty ? "Review the selected calendar, event details and every invitee. Creating this event may send invitations." : options.reviewRequiredCalendarIDs.contains(draft.calendarID) ? "Saved to the selected calendar with no attendees. Review the calendar, detected date and reminders before creating the event." : "Saved to your unshared calendar with no attendees. No invitations are sent. Review the detected date and reminders before creating the event.").font(.nativeInterface).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                }
                }.frame(height:480)
                HStack(spacing:12) { if let problem = problem(options) { Text(problem).font(.nativeDetail).foregroundColor(NativeChatColors.warning).fixedSize(horizontal:false,vertical:true) }; Spacer(minLength:0); Button(draft.attendees.isEmpty ? "Create event" : "Create & invite") { create(options) }.disabled(busy || !valid || !model.canCreateCalendarEvent(post)) }
            }
            if busy {
                ProgressView((kind == .event ? options : taskOptions) == nil ? "Loading Calendar…" : (kind == .event ? "Creating event…" : "Creating task…"))
            }
            if let error { Text(error).foregroundColor(NativeChatColors.warning).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
        }.padding(20).frame(width: 560).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .environment(\.timeZone, TimeZone(identifier: kind == .event ? draft.timeZoneID : taskDraft.timeZoneID) ?? .current)
            .disabled(busy || model.calendarBusy)
            .interactiveDismissDisabled(busy)
            .modifier(NativeUnfinishedWorkTracking(model:model,work:unfinishedWork))
            .onAppear { appear() }
            .onDisappear { task?.cancel() }
            .onChange(of:draft) { _ in reviewedInvitationDraft = nil }
            .onChange(of:pendingInviteeEmail) { _ in reviewedInvitationDraft = nil }
            .onChange(of: model.accountGeneration) { if $0 != epoch { dismiss() } }
            .onChange(of: model.connected) { if !$0 { dismiss() } }
    }
    private func appear() {
        epoch = model.accountGeneration;model.refreshCalendarCreationRecovery()
        #if DEBUG
        if fixedRenderFixture { return }
        #endif
        loadIfAvailable()
    }
    private var recurrenceStart: Date {
        guard draft.allDay,let zone = TimeZone(identifier:draft.timeZoneID) else { return draft.start }
        var local = Calendar(identifier:.gregorian);local.timeZone = zone
        var utc = Calendar(identifier:.gregorian);utc.timeZone = TimeZone(secondsFromGMT:0)!
        return utc.date(from:local.dateComponents([.year,.month,.day],from:draft.start)) ?? draft.start
    }
    /// Says why the event cannot be saved yet. A half typed invitee has its own line beside the field.
    private func problem(_ options: NativeCalendarSnapshot) -> String? {
        guard !busy, let calendar = options.calendars.first(where: { $0.id == draft.calendarID }) else { return nil }
        if let problem = draft.problem(in: calendar) { return problem }
        if options.reviewRequiredCalendarIDs.contains(calendar.id), reviewedSharedCalendarID != calendar.id { return NativeLocalizedStrings.text("Review who can see this calendar first.") }
        if !pendingInviteeEmail.isEmpty { return NativeLocalizedStrings.text("Add or clear this email before creating the event.") }
        if !draft.attendees.isEmpty, reviewedInvitationDraft != draft { return NativeLocalizedStrings.text("Review the invitees and event details first.") }
        return nil
    }
    private var valid: Bool {
        guard let calendar = options?.calendars.first(where: { $0.id == draft.calendarID }) else { return false }
        guard options?.reviewRequiredCalendarIDs.contains(calendar.id) != true || reviewedSharedCalendarID == calendar.id else { return false }
        guard pendingInviteeEmail.isEmpty,draft.attendees.isEmpty || reviewedInvitationDraft == draft else { return false }
        return (try? draft.parameters(calendar: calendar)) != nil
    }
    private func loadIfAvailable() {
        guard model.calendarRecoveryError == nil, !model.uncertainCalendarPosts.contains(post.id) else { return }
        if kind == .event { load(preservingDraft:!draft.calendarID.isEmpty) }
        else { loadTask() }
    }
    private func taskForm(_ snapshot: NativeCalendarSnapshot) -> some View {
        let hasDates = taskDraft.start != nil || taskDraft.due != nil
        let components: DatePickerComponents = taskDraft.allDay ? [.date] : [.date, .hourAndMinute]
        let list = snapshot.calendars.first(where: { $0.id == taskDraft.listID })
        let valid = list.map { (try? taskDraft.parameters(list:$0)) != nil } ?? false
        return VStack(alignment:.leading,spacing:16) {
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    TextField("Task title",text:$taskDraft.title).accessibilityLabel("Task title")
                    Picker("Task list",selection:$taskDraft.listID) {
                        ForEach(snapshot.calendars) { Text($0.cal_displayname).tag($0.id) }
                    }
                    Toggle("Start date",isOn:taskDateEnabled($taskDraft.start))
                    if taskDraft.start != nil { DatePicker("Starts",selection:taskDate($taskDraft.start),displayedComponents:components) }
                    Toggle("Due date",isOn:taskDateEnabled($taskDraft.due))
                    if taskDraft.due != nil { DatePicker("Due",selection:taskDate($taskDraft.due),displayedComponents:components) }
                    if hasDates {
                        Toggle("All day",isOn:$taskDraft.allDay)
                        Picker("Time zone",selection:$taskDraft.timeZoneID) {
                            ForEach(Array(Set(TimeZone.knownTimeZoneIdentifiers + [taskDraft.timeZoneID])).sorted(),id:\.self) { Text($0).tag($0) }
                        }
                    }
                    Text("Notes").font(.nativeHeading)
                    NativePurposeEditor(text:$taskDraft.notes,label:NativeLocalizedStrings.text("Task notes"),inset:.zero).frame(height:80).background(Color(nsColor:.textBackgroundColor))
                    if hasDates || !taskDraft.reminders.isEmpty {
                        NativeCalendarReminderEditor(reminders:$taskDraft.reminders,start:taskDraft.start ?? taskDraft.due ?? detected.date,
                                                     taskReference:taskDraft.start != nil ? .start : .end,canAdd:hasDates)
                    }
                    if !valid { Text("Check the task title, dates and reminder references.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                }
            }.frame(height:480)
            HStack { Spacer(); Button("Create task") { createTask(snapshot) }.disabled(!valid || !model.canCreateCalendarEvent(post)) }
        }
    }
    private func taskDateEnabled(_ date: Binding<Date?>) -> Binding<Bool> {
        Binding(get:{ date.wrappedValue != nil },set:{ date.wrappedValue = $0 ? detected.date(in:taskDraft.timeZoneID) : nil })
    }
    private func taskDate(_ date: Binding<Date?>) -> Binding<Date> {
        Binding(get:{ date.wrappedValue ?? detected.date },set:{ date.wrappedValue = $0 })
    }
    private func loadTask() {
        guard !busy else { return }
        busy = true;error = nil;taskOptions = nil
        task = Task { @MainActor in
            defer { busy = false }
            do {
                let loaded = try await model.loadCalendarTaskOptions(for:post);try Task.checkCancellation()
                taskOptions = loaded
                if taskDraft.listID.isEmpty {
                    let text = ChatCalendarDraft.titleAndNotes(from:model.plainMessageText(post))
                    taskDraft = .init(listID:loaded.calendars[0].id,title:text.title,timeZoneID:loaded.timeZoneID,
                                      due:detected.date(in:loaded.timeZoneID),allDay:detected.allDay,notes:text.notes)
                    loadedTaskDraft = taskDraft
                } else if !loaded.calendars.contains(where:{ $0.id == taskDraft.listID }) {
                    taskDraft.listID = loaded.calendars[0].id
                    self.error = NativeLocalizedStrings.object("The task list you chose is no longer listed. “%@” is selected instead.",loaded.calendars[0].cal_displayname)
                }
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
    private func createTask(_ snapshot: NativeCalendarSnapshot) {
        guard !busy,NativeComposerText.allowsComposerAction else { return }
        busy = true;error = nil
        let reviewed = taskDraft
        task = Task { @MainActor in
            defer { busy = false }
            do { _ = try await model.createCalendarTask(reviewed,post:post,snapshot:snapshot);try Task.checkCancellation();created = true }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
    private func load(preservingDraft:Bool = false) {
        guard !busy else { return };busy = true;error = nil;options = nil;reviewedSharedCalendarID = nil;reviewedInvitationDraft = nil
        if !preservingDraft { pendingInviteeEmail = "" }
        let includeShared = includeSharedCalendars
        task = Task { @MainActor in
            defer { busy = false }
            do {
                let loaded = try await model.loadCalendarEventOptions(for:post,includeShared:includeShared);try Task.checkCancellation()
                options = loaded
                if !preservingDraft || draft.calendarID.isEmpty {
                    let text = ChatCalendarDraft.titleAndNotes(from:model.plainMessageText(post)),start = detected.date(in:loaded.timeZoneID)
                    draft = .init(calendarID:loaded.calendars[0].id,title:text.title,start:start,
                                  end:detected.allDay ? start : start.addingTimeInterval(3600),allDay:detected.allDay,timeZoneID:loaded.timeZoneID,notes:text.notes)
                    var calendar = Calendar(identifier:.gregorian);calendar.timeZone = TimeZone(identifier:loaded.timeZoneID) ?? .current
                    draft.recurrence.until = calendar.date(byAdding:.month,value:1,to:start) ?? start
                    loadedDraft = draft
                } else if !loaded.calendars.contains(where:{ $0.id == draft.calendarID }) {
                    draft.calendarID = loaded.calendars[0].id
                    self.error = NativeLocalizedStrings.object("The calendar you chose is no longer listed. “%@” is selected instead.",loaded.calendars[0].cal_displayname)
                }
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
    private func create(_ options: NativeCalendarSnapshot) {
        guard !busy,NativeComposerText.allowsComposerAction else { return }; busy = true; error = nil
        let reviewed = draft,sharedReview = reviewedSharedCalendarID,inviteReview = reviewedInvitationDraft
        task = Task { @MainActor in
            defer { busy = false }
            do { _ = try await model.createCalendarEvent(reviewed,post:post,snapshot:options,sharedCalendarReview:sharedReview,invitationReview:inviteReview); try Task.checkCancellation(); created = true }
            catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}
