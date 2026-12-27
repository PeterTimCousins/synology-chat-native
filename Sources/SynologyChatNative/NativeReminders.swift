import SwiftUI

struct NativeReminderEditor:View {
    @ObservedObject var model:NativeChatPreviewModel
    let post:ChatPost
    @Environment(\.dismiss) private var dismiss
    @State private var date = ChatScheduleDraft.defaultDate()
    @State private var delay: ChatScheduleDelay? = .tenMinutes
    @State private var original:Double?
    @State private var busy = false
    @State private var uncertain = false
    /// Another client changed this reminder, so saving needs its present time first.
    @State private var outdated = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    @State private var session = -1
    var body:some View {
        VStack(alignment:.leading,spacing:20) {
            HStack {
                Label(original == nil || original == 0 ? "Remind me about this" : "Edit reminder",systemImage:"bell.badge").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
                Spacer()
                Button { dismiss() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close reminder editor").buttonStyle(NativeToolbarButtonStyle()).disabled(busy)
            }
            VStack(alignment:.leading,spacing:8) {
                Text(model.names[post.creator_id] ?? "Message").font(.nativeHeading)
                NativeCappedMessage(height:190) { NativeMessageSummary(post:post,model:model,hashtagAction:.inactive,offersFileActions:false,maximumImageWidth:220) }
            }.padding(16).frame(maxWidth:.infinity,alignment:.leading).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
            if original != nil {
                NativeFutureTimePicker(label: "Remind at", dateLabel: "Reminder time", date: $date, delay: $delay, now: { model.scheduleNow })
                if delay != nil {
                    Text("Only you receive this reminder. The delay starts when you save it.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                } else {
                    Text("Only you receive this reminder. Times use \(TimeZone.current.identifier).").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
            }
            if let failure {
                Text(failure)
                    .font(.nativeInterface)
                    .foregroundColor(NativeChatColors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if (original ?? 0) > 0 { Button("Remove reminder",role:.destructive) { change(remove:true) }.disabled(busy || uncertain || !model.canChangeReminder(post)) }
                Spacer()
                if uncertain || outdated || original == nil { Button("Refresh") { load() }.disabled(busy) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button("Save reminder") { change(remove:false) }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.return,modifiers:.command)
                    .disabled(busy || uncertain || original == nil || (delay == nil && (try? ChatReminderTime.future(date, now: model.scheduleNow)) == nil) || !((original ?? 0) > 0 ? model.canChangeReminder(post) : model.canRemind(post)))
            }
        }.padding(20).frame(width:530).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(busy)
            .onAppear { session = model.accountGeneration;load() }
            .task(id: model.accountGeneration) { await model.loadSchedulingClock() }
            .onDisappear { task?.cancel();task = nil }
            .onChange(of:model.accountGeneration) { if $0 != session { dismiss() } }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.channels) { _ in if !model.canBrowseReminders(channelID:post.channel_id) { dismiss() } }
    }
    private func load() {
        task?.cancel();busy = true;failure = nil
        task = Task { @MainActor in
            defer { busy = false }
            do {
                let time = try await model.reminderTime(for: post)
                try Task.checkCancellation()
                if time > 0 {
                    date = Date(timeIntervalSince1970: time / 1000)
                    delay = nil
                } else if original != 0 {
                    date = ChatScheduleDraft.defaultDate(now: model.scheduleNow)
                    delay = .tenMinutes
                }
                original = time
                uncertain = false;outdated = false
            }
            catch is CancellationError { }
            catch { failure = "Could not load this reminder. Refresh to try again." }
        }
    }
    private func change(remove:Bool) {
        guard let original else { return }
        let submittedAt = Date()
        let time: ChatReminderTime = remove ? .remove : (delay.map(ChatReminderTime.after) ?? .at(date))
        busy = true;failure = nil
        task = Task { @MainActor in
            defer { busy = false }
            do {
                guard model.accountGeneration == session else { return }
                try await model.changeReminder(post, to: time, expectedTime: original, submittedAt: submittedAt)
                try Task.checkCancellation()
                dismiss()
            }
            catch is CancellationError {
                if !Task.isCancelled,model.accountGeneration == session { failure = NativeLocalizedStrings.text("Nothing was changed. Check the connection and try again.") }
            }
            catch {
                failure = error.localizedDescription
                // Unless the answer was lost, nothing changed, so the person can correct the time and save again.
                let result = error as? ChatReminderFailure
                uncertain = result?.uncertain == true;outdated = result?.uncertain == false
            }
        }
    }
}

struct NativeRemindersView:View {
    @ObservedObject var model:NativeChatPreviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var channelID:Int64 = 0
    @State private var rows:[ChatReminder] = []
    @State private var query = ""
    @State private var busy = false
    @State private var loaded = false
    @State private var changedMeanwhile = false
    @State private var uncertainAction = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    @State private var request = UUID()
    @State private var session = -1
    @State private var editing:ChatReminder?
    @State private var removing:ChatReminder?
    @State private var expanded:Set<Int64> = []
    @State private var previewOwner = UUID()
    private var channels:[ChatChannel] { model.channels.filter { model.canBrowseReminders(channelID:$0.id) } }
    private var filtered:[ChatReminder] { rows.filter { query.isEmpty || model.plainMessageText($0.post).matchesName(query) || (model.names[$0.post.creator_id] ?? "").matchesName(query) || ($0.post.file_props?.name ?? "").matchesName(query) } }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Label("Reminders",systemImage:"bell.badge").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
                Spacer()
                Button { load() } label: { Image(systemName:"arrow.clockwise") }.accessibilityLabel("Refresh reminders").disabled(busy || model.reminderBusy || channelID == 0)
                Button { dismiss() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close reminders").keyboardShortcut(.cancelAction).disabled(model.reminderBusy)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            HStack {
                Picker("Conversation",selection:$channelID) { ForEach(channels) { channel in Text(model.title(channel)).tag(channel.id) } }.accessibilityLabel("Reminder conversation").disabled(model.reminderBusy)
                TextField("Filter reminders",text:$query).textFieldStyle(.nativeDialog).accessibilityLabel("Filter reminders")
            }.padding(.horizontal,20).padding(.bottom,16)
            Divider().overlay(NativeChatColors.separator)
            if let failure { Text(failure).foregroundColor(NativeChatColors.warning).font(.nativeInterface).frame(maxWidth:.infinity,alignment:.leading).padding(16) }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    if busy && rows.isEmpty { ProgressView("Loading reminders…").frame(maxWidth:.infinity).padding(30) }
                    if loaded && !busy && filtered.isEmpty {
                        VStack(spacing:12) {
                            Image(systemName:"bell").font(.system(size:30))
                            Text(query.isEmpty ? "No reminders in this conversation" : "No matching reminders").font(.nativeHeading)
                            Text("Choose Remind me… from a message’s menu.").font(.nativeInterface)
                        }.foregroundColor(NativeChatColors.muted).frame(maxWidth:.infinity).padding(.vertical,60)
                    }
                    ForEach(filtered) { reminder in row(reminder) }
                }.padding(20)
            }
            HStack { Text("Personal reminders · \(TimeZone.current.identifier)");Spacer();Text("\(rows.count) \(rows.count == 1 ? "reminder" : "reminders")") }.font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(20)
        }.frame(width:720,height:600).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(model.reminderBusy)
            .task(id: model.accountGeneration) { await model.loadSchedulingClock() }
            .onAppear { session = model.accountGeneration;model.watchCollection(previewOwner,channelID:nil);model.setConversationSheet(previewOwner,presented:true);model.conversationLibraryVisible = true;channelID = channels.first(where:{ $0.id == model.selection })?.id ?? channels.first?.id ?? 0;load() }
            .onDisappear { request = UUID();task?.cancel();task = nil;rows = [];model.stopWatchingCollection(previewOwner);model.setConversationSheet(previewOwner,presented:false);model.conversationLibraryVisible = false }
            .onChange(of:channelID) { _ in rows = [];loaded = false;load() }
            .onChange(of:model.reminderRevision) { _ in reload() }
            .onReceive(model.collectionResyncs) { if $0 == model.accountGeneration { reload() } }
            .onChange(of:busy || model.reminderBusy || removing != nil) { if !$0,changedMeanwhile { reload() } }
            .onChange(of:model.accountGeneration) { if $0 != session { dismiss() } }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.channels) { _ in if !model.canBrowseReminders(channelID:channelID) { rows = [];dismiss() } }
            .modifier(NativeListPreviews(model:model,owner:previewOwner,sourceContextLabel:"Reminder",closeList:{ dismiss() }))
            .onChange(of:channelID) { _ in expanded = [];model.closeCollectionPreviews(owner:previewOwner) }
            .sheet(item:$editing,onDismiss:{ model.conversationLibraryVisible = true;load() }) { NativeReminderEditor(model:model,post:$0.post) }
            .alert("Remove this reminder?",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),presenting:removing) { reminder in
                Button("Keep reminder",role:.cancel) { removing = nil }
                Button("Remove reminder",role:.destructive) { remove(reminder);removing = nil }
            } message: { _ in Text("This removes your reminder. The message stays in the conversation.") }
    }
    private func row(_ reminder:ChatReminder) -> some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(model.formattedDate(reminder.date),systemImage:"bell").font(.nativeHeading).foregroundColor(NativeChatColors.text)
                Spacer()
                if reminder.date <= model.scheduleNow { Text("Due").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            }
            HStack { NativeUserIdentity(model:model,userID:reminder.post.creator_id,size:26,showsName:true);Spacer() }
            if (reminder.post.delete_at ?? 0) > 0 { Text("Message deleted") }
            else {
                NativeMessageSummary(post:reminder.post,model:model,openImage:{ openImage(reminder.post) },
                    openDocument:{ model.openCollectionDocument(reminder.post,owner:previewOwner,playMedia:model.documentKind(reminder.post)?.isMedia == true) },
                    expandExcerpt:expanded.contains(reminder.id) ? nil : { expanded.insert(reminder.id) },hashtagAction:.inactive,
                    showPollInConversation:{ show(reminder) },closeList:{ dismiss() })
            }
            HStack {
                Button("Show in conversation") { show(reminder) }.disabled(busy || model.isEditingMessage || (reminder.post.delete_at ?? 0) > 0)
                Spacer()
                Button("Edit") { editing = reminder }.disabled(!model.canChangeReminder(reminder.post) || busy || uncertainAction)
                Button("Remove") { removing = reminder }.disabled(!model.canChangeReminder(reminder.post) || busy || uncertainAction)
            }.font(.nativeInterface).buttonStyle(NativeToolbarButtonStyle())
        }.padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
    }
    private func show(_ reminder:ChatReminder) {
        if model.navigateToMessage(channelID: reminder.post.channel_id, postID: reminder.id, threadID: reminder.post.isReply ? reminder.post.thread_id : nil) { dismiss() }
    }
    private func openImage(_ post:ChatPost) {
        guard !busy,model.canReadCollectionImage(post) else { return }
        model.openSearchImage(post,context:rows.map(\.post),owner:previewOwner,inCollection:true)
    }
    /// A change that arrives during another step is read once that step ends. Closing the editor always reads the list again.
    private func reload() {
        changedMeanwhile = busy || model.reminderBusy || editing != nil || removing != nil
        if !changedMeanwhile { load() }
    }
    private func load() {
        task?.cancel();let key = UUID();request = key;failure = nil;changedMeanwhile = false
        guard channelID > 0 else { busy = false;return };busy = true
        task = Task { @MainActor in
            defer { if request == key { busy = false } }
            do { let result = try await model.reminders(channelID:channelID);try Task.checkCancellation();guard request == key else { return };rows = result;loaded = true;uncertainAction = false }
            catch is CancellationError { }
            catch { if request == key { failure = "Could not load reminders. Refresh to try again." } }
        }
    }
    private func remove(_ reminder:ChatReminder) {
        guard session == model.accountGeneration,model.connected,reminder.post.channel_id == channelID else { return }
        let expected = session,channel = channelID
        task?.cancel();busy = true;failure = nil
        task = Task { @MainActor in
            guard !Task.isCancelled,model.accountGeneration == expected,channelID == channel else { return }
            do {
                try await model.changeReminder(reminder.post,date:nil,expectedTime:reminder.remindAt);try Task.checkCancellation()
                guard model.accountGeneration == expected,channelID == channel else { return }
                busy = false;load()
            }
            catch is CancellationError {
                busy = false
                if !Task.isCancelled,model.accountGeneration == expected { failure = NativeLocalizedStrings.text("Nothing was changed. Check the connection and try again.") }
            }
            catch { busy = false;uncertainAction = (error as? ChatReminderFailure)?.uncertain == true;failure = error.localizedDescription }
        }
    }
}
