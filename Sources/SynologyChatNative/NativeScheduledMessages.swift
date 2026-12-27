import SwiftUI

struct NativeFutureTimePicker: View {
    let label: LocalizedStringKey
    let dateLabel: LocalizedStringKey
    @Binding var date: Date
    @Binding var delay: ChatScheduleDelay?
    /// Set when the dialog does not say itself that a time has passed.
    var now: (() -> Date)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            fields
            if delay == nil, let now {
                TimelineView(.periodic(from: Date(), by: 5)) { _ in
                    if date <= now() { Text("Choose a time in the future.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                }
            }
        }
    }
    private var fields: some View {
        HStack {
            Picker(label, selection: $delay) {
                Text("Custom time").tag(nil as ChatScheduleDelay?)
                ForEach(ChatScheduleDelay.allCases, id: \.self) { delay in
                    Text(verbatim: delay.title).tag(Optional(delay))
                }
            }.pickerStyle(.menu).fixedSize()
            if delay == nil {
                DatePicker(dateLabel, selection: Binding(get: { date }, set: { date = ChatScheduleDraft.minutePrecision($0) }),
                           displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden().datePickerStyle(.field).accessibilityLabel(Text(dateLabel))
            }
        }
    }
}

struct NativeScheduleComposer:View {
    @ObservedObject var model:NativeChatPreviewModel
    let channelID:Int64
    var editing:ChatScheduledMessage? = nil
    var entry: ChatScheduleEntry = .independent
    var recoveredDraft: ChatScheduleDraft? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ChatScheduleDraft()
    @State private var initialized = false
    @State private var initialDraft: ChatScheduleDraft?
    @State private var previousRetainedDraft: ChatScheduleDraft?
    @State private var confirmDiscard = false
    private var hasDiscardableChanges: Bool {
        guard let initialDraft, confirmed == nil, !uncertain else { return false }
        return (editing != nil || entry == .independent) && initialDraft != draft
    }
    private func requestClose() {
        if hasDiscardableChanges { confirmDiscard = true } else { dismiss() }
    }
    @State private var session = -1
    @State private var busy = false
    @State private var uncertain = false
    @State private var failure:String?
    @State private var confirmed:ChatScheduledMessage?
    @State private var task:Task<Void,Never>?
    @State private var editorTarget = NativeComposerText.EditorTarget()
    @State private var emoji = false
    @State private var focused = false
    @State private var selection = NSRange(location:NSNotFound,length:0)
    private var valid:Bool { (try? draft.validated(now: model.scheduleNow)) != nil }
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Label(editing == nil ? "Schedule a message" : "Edit scheduled message",systemImage:"clock.badge.checkmark").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle()
                Spacer()
                Button { requestClose() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close scheduled message editor").disabled(busy)
            }.nativeDialogBar().buttonStyle(NativeToolbarButtonStyle())
            NativeWaitingNotificationNotice(model:model)
            Divider().overlay(NativeChatColors.separator)
            if let confirmed {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("Scheduled",systemImage:"checkmark.circle.fill").nativeDialogTitle().foregroundColor(NativeChatColors.success)
                        Text(model.formattedDate(confirmed.date)).font(.nativeHeading)
                        NativeScheduledMessageBody(model: model, channelID: channelID, job: confirmed)
                            .padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
                        Text("Synology Chat will send this even when the app is closed. You can edit or cancel it in Scheduled messages.").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                    }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if busy || editing != nil || (model.pendingScheduledCreations[channelID] == nil && model.scheduleCreationRecoveryError == nil) {
                VStack(alignment:.leading,spacing:14) {
                    Text(model.channels.first(where:{ $0.id == channelID }).map(model.title) ?? "Conversation").font(.nativeHeading)
                    NativeFutureTimePicker(label: "Send at", dateLabel: "Scheduled send time", date: $draft.date, delay: $draft.delay, now: { model.scheduleNow })
                    if draft.delay != nil {
                        Text("The delay starts when you submit this message.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    } else {
                        Text("Times use \(TimeZone.current.identifier). Delivery is handled by the server.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    }
                    NativeAutocompleteComposer(model:model,channelID:channelID,text:$draft.message,selection:$selection,focused:$focused,label:"Scheduled message text",help:NativeLocalizedStrings.text("Write your scheduled message. Type @ to mention someone, # for a hashtag or : for an emoji."),minimumHeight:28,maximumHeight:.infinity,isScheduledMessage:true,onCancel:{ if !busy { requestClose() } },editorTarget:editorTarget)
                        .frame(minHeight:190,maxHeight:.infinity).padding(10).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                    HStack {
                        Button { emoji.toggle() } label: { Label("Emoji",systemImage:"face.smiling") }.buttonStyle(NativeToolbarButtonStyle()).popover(isPresented:$emoji) {
                            NativeReactionPicker(title: "Insert emoji", preferences: model.emojiPreferences) { kind in
                                guard session == model.accountGeneration, model.selection == channelID, !busy, !uncertain,
                                      editorTarget.insert(kind, into: draft.message) else { return }
                                model.emojiPreferences.record(kind)
                            }
                        }.onChange(of: emoji) { editorTarget.followPicker(open: $0, $focused) }
                        Spacer()
                        Text("\(draft.message.utf16.count) / 2,000").font(.nativeDetail).monospacedDigit().foregroundColor(ChatMessageText.isAllowed(draft.message) ? NativeChatColors.muted : NativeChatColors.warning)
                    }
                    NativeMessageLengthNotice(text:draft.message)
                }.padding(20).disabled(busy || uncertain)
            } else {
                NativeScheduledCreationRecoveryPanel(model:model,channelID:channelID)
                Spacer(minLength:0)
            }
            if editing == nil,confirmed != nil { NativeScheduledCreationRecoveryPanel(model:model,channelID:channelID) }
            if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).padding(.horizontal,20) }
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Button("Stop waiting") { task?.cancel() }.buttonStyle(NativeDialogButtonStyle())
                }
                Spacer()
                if confirmed != nil { Button("Done") { dismiss() }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.defaultAction) }
                else if uncertain { Button("Close and check scheduled messages") { dismiss() }.buttonStyle(NativeSendButtonStyle()) }
                else if !busy && editing == nil && (model.pendingScheduledCreations[channelID] != nil || model.scheduleCreationRecoveryError != nil) {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                else {
                    Button("Cancel") { requestClose() }.keyboardShortcut(focused ? nil : .cancelAction).disabled(busy)
                    Button(editing == nil ? "Schedule message" : "Save changes") { guard NativeComposerText.allowsComposerAction else { return };submit() }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.return,modifiers:.command).disabled(!valid || busy || model.scheduleBusy || !model.canInteract || (editing == nil && (model.pendingScheduledCreations[channelID] != nil || model.scheduleCreationRecoveryError != nil)))
                }
            }.padding(20)
        }.frame(width:700,height:570).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(busy || hasDiscardableChanges)
            .modifier(NativeUnfinishedWorkTracking(model:model,work:busy ? .submission : editing != nil && hasDiscardableChanges ? .scheduledMessage : nil))
            .alert("Discard scheduled message changes?", isPresented: $confirmDiscard) {
                Button("Keep editing", role: .cancel) {}
                Button("Discard changes", role: .destructive) {
                    if editing == nil, session == model.accountGeneration, model.selection == channelID,
                       model.retainedScheduleDraft(channelID:channelID,entry:entry) == draft {
                        model.retainScheduleDraft(previousRetainedDraft,channelID:channelID,entry:entry)
                    }
                    dismiss()
                }
            }
            .onAppear {
                model.conversationLibraryVisible = true
                guard !initialized else { return };initialized = true;session = model.accountGeneration
                previousRetainedDraft = editing == nil ? model.scheduleDraftToContinue(channelID:channelID,entry:entry) : nil
                if let editing { draft = recoveredDraft ?? .init(message:editing.message,date:editing.date) }
                else if let saved = previousRetainedDraft { draft = saved }
                else if entry == .messageDraft { let text = model.drafts[channelID] ?? "";draft.message = text;draft.sourceComposerText = text.isEmpty ? nil : text }
                initialDraft = draft
                focused = true
            }
            .onChange(of:draft) { value in if initialized,editing == nil,confirmed == nil,model.connected,model.accountGeneration == session { model.retainScheduleDraft(value == initialDraft ? previousRetainedDraft : value,channelID:channelID,entry:entry) } }
            .task(id: model.accountGeneration) { await model.loadSchedulingClock() }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.accountGeneration) { if $0 != session { dismiss() } }
            .onChange(of:model.selection) { if $0 != channelID { dismiss() } }
            .onChange(of:model.selectedChannel?.encrypted) { if $0 != false { dismiss() } }
            .onDisappear { task?.cancel();task = nil;model.conversationLibraryVisible = false }
    }
    private func submit() {
        let submittedAt = Date()
        let submittedDraft = draft
        busy = true;failure = nil
        task = Task { @MainActor in
            defer { busy = false }
            do {
                guard session == model.accountGeneration, channelID == model.selection else { return }
                let result = try await model.saveScheduledMessage(channelID:channelID,draft:submittedDraft,editing:editing,entry:entry,submittedAt:submittedAt)
                guard model.accountGeneration == session, model.selection == channelID else { return }
                confirmed = result
            } catch is CancellationError {
                if model.accountGeneration == session, model.selection == channelID {
                    failure = "Stopped before the change was sent."
                }
            } catch {
                failure = error.localizedDescription
                uncertain = (error as? ChatScheduleFailure)?.uncertain ?? false
            }
        }
    }
}

struct NativeScheduledMessagesView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let channelID:Int64
    @Environment(\.dismiss) private var dismiss
    @State private var rows:[ChatScheduledMessage] = []
    @State private var loaded = false
    @State private var loading = false
    @State private var cancellationNotice: String?
    @State private var failure:String?
    /// Reading the list again by itself does not remove this.
    @State private var cancellationFailure:String?
    @State private var task:Task<Void,Never>?
    @State private var requestID = UUID()
    @State private var session = -1
    private struct EditorSelection: Identifiable {
        let job: ChatScheduledMessage
        var draft: ChatScheduleDraft? = nil
        var id: Int64 { job.id }
    }
    @State private var editing: EditorSelection?
    @State private var discarding: ChatScheduledEditAttempt?
    private var savedEdits: [ChatScheduledEditAttempt] {
        (model.scheduledEditAttempts[channelID] ?? [:]).values.sorted { $0.original.id < $1.original.id }
    }
    @State private var cancellation:ChatScheduledMessage?
    @State private var creating = false
    @State private var uncertain = false
    var body:some View {
        VStack(spacing:0) {
            HStack {
                VStack(alignment:.leading,spacing:5) {
                    Text("Scheduled messages").nativeDialogTitle()
                    Text(model.channels.first(where:{ $0.id == channelID }).map(model.title) ?? "Conversation").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
                Spacer()
                Button { creating = true } label: { Image(systemName:"plus") }.accessibilityLabel("New scheduled message").disabled(!model.canCreateSchedule || loading || uncertain)
                Button { cancellationFailure = nil;load() } label: { Image(systemName:"arrow.clockwise") }.accessibilityLabel("Refresh scheduled messages").disabled(loading || model.scheduleBusy)
                Button { dismiss() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close scheduled messages").keyboardShortcut(.cancelAction).disabled(model.scheduleBusy)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            NativeWaitingNotificationNotice(model:model)
            Divider().overlay(NativeChatColors.separator)
            NativeScheduledCreationRecoveryPanel(model:model,channelID:channelID)
            if let cancellationNotice {
                Text(verbatim: cancellationNotice).font(.nativeInterface).foregroundColor(NativeChatColors.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            if let failure = failure ?? cancellationFailure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).frame(maxWidth:.infinity,alignment:.leading).padding(16) }
            if rows.isEmpty && savedEdits.isEmpty && !loaded && failure == nil { Spacer();ProgressView("Loading scheduled messages…");Spacer() }
            else if rows.isEmpty && savedEdits.isEmpty {
                Spacer()
                Image(systemName:"clock").font(.system(size:35)).foregroundColor(NativeChatColors.muted)
                Text(loaded ? "No scheduled messages" : "Could not load scheduled messages").font(.nativeHeading).padding(.top,10)
                if loaded {
                    Text("Pending sends for this conversation appear here.").font(.nativeInterface).foregroundColor(NativeChatColors.muted).padding(.top,4)
                } else {
                    Button("Retry") { load() }.buttonStyle(NativeDialogButtonStyle())
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing:12) {
                        ForEach(savedEdits) { attempt in
                            savedEdit(attempt, current: rows.first { $0.id == attempt.original.id })
                        }
                        ForEach(rows.filter { model.scheduledEditAttempts[channelID]?[$0.id] == nil }) { job in
                            VStack(alignment:.leading,spacing:12) {
                                HStack {
                                    Label(model.formattedDate(job.date),systemImage:"clock").font(.nativeHeading).foregroundColor(NativeChatColors.text)
                                    Spacer()
                                    Button("Edit") { editing = EditorSelection(job: job) }.buttonStyle(NativeDialogButtonStyle()).disabled(!model.selectedConversationIsWritable || job.date <= model.scheduleNow)
                                    Button { cancellation = job } label: { Image(systemName:"trash") }.accessibilityLabel("Cancel scheduled message \(NativeMessageCommands.excerpt(job.message, mentions: model.mentionNames))").buttonStyle(NativeToolbarButtonStyle())
                                }.disabled(!loaded || model.scheduleBusy || loading || uncertain || !model.canInteract)
                                NativeScheduledMessageBody(model: model, channelID: channelID, job: job)
                                if job.date <= model.scheduleNow { Text("Delivery is due. Refresh to check whether the server has sent it.").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                            }.padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                        }
                    }.padding(20)
                }
            }
            HStack {
                if loading || model.scheduleBusy { ProgressView().controlSize(.small) }
                Text("Scheduled by you · \(TimeZone.current.identifier)").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                Spacer()
                if loaded { Text("\(rows.count) pending").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            }.padding(20)
        }.frame(width:720,height:600).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent).interactiveDismissDisabled(model.scheduleBusy)
            .modifier(NativeUnfinishedWorkTracking(model:model,work:model.scheduleBusy ? .submission : nil))
            .onAppear { session = model.accountGeneration;model.conversationLibraryVisible = true;load() }
            .onDisappear { task?.cancel();task = nil;rows = [];model.conversationLibraryVisible = false }
            .task(id: model.accountGeneration) { await model.loadSchedulingClock() }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.accountGeneration) { if $0 != session { dismiss() } }
            .onChange(of:model.selection) { if $0 != channelID { dismiss() } }
            .onChange(of:model.selectedChannel?.encrypted) { if $0 != false { dismiss() } }
            .onChange(of:model.scheduleRevision) { _ in if !model.scheduleBusy,!loading,editing == nil,!creating,cancellation == nil { load() } }
            .onReceive(Timer.publish(every:15,on:.main,in:.common).autoconnect()) { _ in if !model.scheduleBusy,!loading,editing == nil,!creating,cancellation == nil { load() } }
            .sheet(item:$editing,onDismiss:{ model.conversationLibraryVisible = true;load() }) { selection in
                NativeScheduleComposer(model:model,channelID:channelID,editing:selection.job,recoveredDraft:selection.draft)
            }
            .sheet(isPresented:$creating,onDismiss:{ model.conversationLibraryVisible = true;load() }) { NativeScheduleComposer(model:model,channelID:channelID) }
            .alert("Discard your local edit?", isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }), presenting: discarding) { attempt in
                Button("Keep draft", role: .cancel) { discarding = nil }
                Button("Discard draft", role: .destructive) {
                    model.discardScheduledEdit(attempt, channelID: channelID)
                    discarding = nil
                }
            } message: { _ in Text("This removes the saved draft from this app session.") }
            .alert("Cancel this scheduled message?",isPresented:Binding(get:{ cancellation != nil },set:{ if !$0 { cancellation = nil } }),presenting:cancellation) { job in
                Button("Keep scheduled",role:.cancel) { cancellation = nil }
                Button("Cancel scheduled message",role:.destructive) { cancel(job);cancellation = nil }
            } message: { _ in Text("The server will not send it if cancellation succeeds before delivery.") }
    }
    /// The text as the editor shows it, with names instead of mention tokens.
    private func named(_ message: String) -> String {
        NativeComposerTokens.display(message, attributes: [:], mentionNames: model.mentionNames).string
    }
    private func savedEdit(_ attempt: ChatScheduledEditAttempt, current: ChatScheduledMessage?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Unconfirmed edit", systemImage: "pencil.and.outline").font(.nativeHeading)
            Text("Your draft · \(model.formattedDate(attempt.draft.date))").font(.nativeHeading)
            Text(verbatim: named(attempt.draft.message)).textSelection(.enabled)
            if loaded, let current {
                Divider()
                Text("Currently scheduled · \(model.formattedDate(current.date))").font(.nativeHeading)
                Text(verbatim: named(current.message)).textSelection(.enabled)
            } else if loaded {
                Text("This message is no longer in the pending list.").font(.nativeInterface)
            }
            HStack {
                Button("Discard local draft…") { discarding = attempt }
                Spacer()
                if loaded, let current {
                    Group {
                        Button("Cancel scheduled message…") { cancellation = current }
                        Button("Continue editing") { editing = EditorSelection(job: current, draft: attempt.draft) }
                    }.disabled(loading || uncertain || !model.canInteract || current.date <= model.scheduleNow)
                }
            }.buttonStyle(NativeToolbarButtonStyle()).disabled(model.scheduleBusy)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
    }
    private func load() {
        task?.cancel();let key = UUID();requestID = key;loading = true;failure = nil
        task = Task { @MainActor in
            defer { if requestID == key { loading = false } }
            do { let result = try await model.scheduledMessages(channelID:channelID);try Task.checkCancellation();guard requestID == key else { return };rows = result;loaded = true;uncertain = false }
            catch is CancellationError { }
            catch { if requestID == key { loaded = false;failure = error.localizedDescription } }
        }
    }
    private func cancel(_ job:ChatScheduledMessage) {
        guard session == model.accountGeneration,model.connected,model.selection == channelID else { return }
        let expected = session
        task?.cancel();cancellationFailure = nil
        task = Task { @MainActor in
            guard !Task.isCancelled,model.accountGeneration == expected,model.selection == channelID else { return }
            do {
                let outcome = try await model.cancelScheduledMessage(job,channelID:channelID)
                try Task.checkCancellation()
                guard model.accountGeneration == expected,model.selection == channelID else { return }
                rows.removeAll { $0.id == job.id };failure = nil
                cancellationNotice = outcome.notice
            }
            catch is CancellationError { }
            catch { cancellationFailure = error.localizedDescription;uncertain = (error as? ChatScheduleFailure)?.uncertain ?? false }
        }
    }
}

private struct NativeScheduledMessageBody: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channelID: Int64
    let job: ChatScheduledMessage
    @State private var applicationLink: URL?
    @State private var opening: Task<Void, Never>?
    @State private var failure: String?

    var body: some View {
        let names = model.mentionNames
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(ChatMessageFormatting.blocks(job.message).enumerated()), id: \.offset) { _, block in
                NativeFormattedMessageBlock(block: block, mentions: names, hashtagLinks: false, highlightBroadcastMentions: false)
            }
            if let failure { Text(verbatim: failure).font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
        }
        .environment(\.openURL, OpenURLAction { destination in
            guard ChatMessageLinks.messageURL(destination.absoluteString) == destination else { return .discarded }
            if ChatMessageLinkPresentation.isLINE(destination) { applicationLink = destination }
            else { open(destination) }
            return .handled
        })
        .alert("Open LINE?", isPresented: Binding(get: { applicationLink != nil }, set: { if !$0 { applicationLink = nil } }), presenting: applicationLink) { destination in
            Button("Cancel", role: .cancel) { }
            Button("Open LINE") { open(destination) }
        } message: { destination in Text(verbatim: ChatMessageLinkPresentation.message(destination, flagged: false)) }
        .onChange(of: job) { _ in clearLink() }
        .onChange(of: model.accountGeneration) { _ in clearLink() }
        .onDisappear { clearLink() }
    }

    private func clearLink() {
        opening?.cancel()
        opening = nil
        applicationLink = nil
        failure = nil
    }

    private func open(_ destination: URL) {
        opening?.cancel()
        failure = nil
        let generation = model.accountGeneration
        opening = Task { @MainActor in
            do {
                try await model.openScheduledMessageLink(destination, job: job, channelID: channelID, account: generation)
            } catch is CancellationError { }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
