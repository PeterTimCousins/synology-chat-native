import SwiftUI
import UniformTypeIdentifiers

struct NativePollCreationSheet: ViewModifier {
    let model: NativeChatPreviewModel
    @Binding var isPresented: Bool
    let channelID: Int64?
    var onDismiss: () -> Void = {}
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented, onDismiss: {
                model.setConversationSheet(owner, presented: false)
                onDismiss()
            }) {
                if let channelID {
                    NativePollComposer(model: model, channelID: channelID)
                        .onAppear { model.setConversationSheet(owner, presented: true) }
                }
            }
            .onDisappear { model.setConversationSheet(owner, presented: false) }
    }
}

struct NativePollComposer:View {
    @ObservedObject var model:NativeChatPreviewModel
    let channelID:Int64
    let editing:ChatPollDetails?
    let saved:()->Void
    @State private var session:Int
    @State private var draft:ChatPollDraft
    /// The poll as it was opened. Option identities are new for every copy, so this one is kept.
    @State private var original:ChatPollDraft
    @State private var confirmDiscard = false
    @State private var questionFocused = false
    @FocusState private var focusedChoice:UUID?
    @State private var busy = false
    @State private var uncertain = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    @State private var chooseLocal = false
    @State private var chooseNAS = false
    @State private var reviewingAttempt = false
    private var protected:Bool { editing == nil && (model.pendingPollCreations[channelID] != nil || model.pollCreationRecoveryError != nil) }
    @Environment(\.dismiss) private var dismiss
    init(model:NativeChatPreviewModel,channelID:Int64,editing:ChatPollDetails? = nil,saved:@escaping ()->Void = {}) {
        self.model = model;self.channelID = channelID;self.editing = editing;self.saved = saved;_session = State(initialValue:model.pollSessionGeneration)
        let draft = editing.map(ChatPollDraft.init) ?? model.pollDrafts[channelID] ?? ChatPollDraft()
        _draft = State(initialValue:draft);_original = State(initialValue:draft)
    }
    /// A new poll's draft is kept for the conversation; changes to an existing poll live only in this window.
    private var hasUnsavedChanges:Bool { editing != nil && draft != original }
    private func close() { if hasUnsavedChanges { confirmDiscard = true } else { dismiss() } }
    private var partial:Bool { (editing?.poll.totalSelections ?? 0) > 0 }
#if DEBUG
    static func renderFixture(model:NativeChatPreviewModel,channelID:Int64,uncertain:Bool = false) -> Self {
        var view = Self(model:model,channelID:channelID);view._uncertain = State(initialValue:uncertain)
        if uncertain { view._failure = State(initialValue:ChatPollCreationFailure.uncertain.message) };return view
    }
#endif
    private var validation:String? { do { _ = try draft.validated(at: model.scheduleNow);return nil } catch { return error.localizedDescription } }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Label(editing == nil ? "Create a poll" : "Edit poll",systemImage:"chart.bar.xaxis").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle();Spacer()
                Button { close() } label: { Image(systemName:"xmark") }.accessibilityLabel("Cancel poll editor").disabled(busy).keyboardShortcut(questionFocused ? nil : .cancelAction)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            NativeWaitingNotificationNotice(model:model)
            Divider().overlay(NativeChatColors.separator)
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    if protected && !busy {
                        VStack(alignment:.leading,spacing:10) {
                            Label("Previous poll attempt",systemImage:"exclamationmark.shield").font(.nativeHeading)
                            Text(model.pollCreationRecoveryError ?? NativeLocalizedStrings.text("A previous attempt may have reached the server. Review its outcome before creating another poll in this conversation.")).font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                            HStack {
                                if model.pendingPollCreations[channelID] != nil { Button("Review previous attempt") { reviewingAttempt = true } }
                                Button("Refresh recovery state") { refreshRecovery() }
                            }.buttonStyle(NativeDialogButtonStyle()).disabled(busy || model.sending)
                        }.nativeCard()
                    }
                    if partial { Text("Voting has started. You can change the closing time and whether people may add options.").font(.nativeInterface).foregroundColor(NativeChatColors.muted) }
                    VStack(alignment:.leading,spacing:8) {
                        Text("Question").font(.nativeHeading)
                        NativeCaptionField(model:model,channelID:channelID,rootID:nil,text:$draft.question,focused:$questionFocused,placeholder:"What would you like to ask?",label:NativeLocalizedStrings.text("Poll question"),insertsPlainNames:true,submit:{ focusedChoice = draft.choices.first?.id },returnAlwaysSubmits:true,cancel:{ if !busy { close() } }).disabled(partial || busy)
                        Text("\(draft.question.utf16.count)/120").font(.nativeDetail).foregroundColor(draft.question.utf16.count > 120 ? NativeChatColors.warning : NativeChatColors.muted).frame(maxWidth:.infinity,alignment:.trailing)
                    }
                    VStack(alignment:.leading,spacing:10) {
                        if editing == nil {
                            if let attachment = model.pollAttachments[channelID] {
                                HStack(spacing:12) {
                                    Image(systemName:"paperclip").foregroundColor(NativeChatColors.muted)
                                    VStack(alignment:.leading,spacing:3) {
                                        Text(attachment.name).font(.nativeHeading).lineLimit(1).truncationMode(.middle)
                                        Text(attachment.sourceLabel + " · " + ByteCountFormatter.string(fromByteCount:attachment.size,countStyle:.file)).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                    };Spacer()
                                    Button("Remove") { model.pollAttachments[channelID] = nil }.buttonStyle(NativeDialogButtonStyle()).disabled(busy || uncertain)
                                }.padding(12).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                            } else {
                                Menu { Button("From this Mac…") { chooseLocal = true };Button("From NAS…") { chooseNAS = true }.disabled(!model.canChooseNASFiles()) } label: { Label("Add an attachment",systemImage:"paperclip") }.menuStyle(.borderlessButton).tint(NativeChatColors.text).fixedSize().disabled(busy || uncertain)
                            }
                            Text("One file is included when you create the poll. The original stays in place.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                        }
                        Text("Options").font(.nativeHeading)
                        ForEach($draft.choices) { $choice in
                            HStack(spacing:10) {
                                Image(systemName:NativePollResultRow.mark(selected:false,multiple:draft.multiple)).foregroundColor(NativeChatColors.muted)
                                TextField("Enter an option",text:$choice.text).textFieldStyle(.nativeDialog).focused($focusedChoice,equals:choice.id).onSubmit { continueChoice(after:choice.id) }.accessibilityLabel("Poll option \((draft.choices.firstIndex(where:{ $0.id == choice.id }) ?? 0)+1)")
                                Button { draft.choices.removeAll { $0.id == choice.id } } label: { Image(systemName:"minus.circle") }.buttonStyle(.plain).accessibilityLabel("Remove poll option").disabled(draft.choices.count <= 2)
                            }
                        }.disabled(partial || busy)
                        Button { addChoice() } label: { Label("Add option",systemImage:"plus") }.buttonStyle(NativeToolbarButtonStyle()).disabled(partial || busy)
                    }
                    Divider().overlay(NativeChatColors.separator)
                    Toggle("Allow multiple choices",isOn:$draft.multiple).disabled(partial || busy)
                    Toggle("Anonymous voting",isOn:$draft.anonymous).disabled(partial || busy)
                    Text("Anonymous polls show vote counts without participant names.").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    Toggle("Let people add options",isOn:$draft.allowAdd).disabled(busy)
                    Toggle("Close at a set time",isOn:$draft.expires).disabled(busy)
                    if draft.expires {
                        NativeFutureTimePicker(label: "Closing time", dateLabel: "Closing time", date: $draft.expiry, delay: $draft.closingDelay)
                            .disabled(busy)
                    }
                    if !draft.question.isEmpty,let validation { Text(validation).font(.nativeInterface).foregroundColor(NativeChatColors.warning) }
                    if let failure { Text(failure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).textSelection(.enabled) }
                }.padding(24)
            }
            Divider().overlay(NativeChatColors.separator)
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Text("Submitting…").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                    Button("Stop waiting") { task?.cancel();task = nil;busy = false;uncertain = editing == nil;failure = "Stopped waiting. Check the conversation before submitting again." }.buttonStyle(NativeDialogButtonStyle())
                }
                Spacer()
                if uncertain { Button("Check conversation") { dismiss() }.buttonStyle(NativeSendButtonStyle()) }
                else { Button(editing == nil ? "Create poll" : "Save poll") { guard NativeComposerText.allowsComposerAction else { return };submit() }.buttonStyle(NativeSendButtonStyle()).keyboardShortcut(.return,modifiers:.command).disabled(busy || protected || validation != nil || !model.canInteract || editing == nil && !model.canCreatePoll) }
            }.padding(20)
        }.frame(minWidth:540,idealWidth:620,maxWidth:820,minHeight:600,idealHeight:740,maxHeight:850)
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .interactiveDismissDisabled(busy || hasUnsavedChanges)
            .modifier(NativeUnfinishedWorkTracking(model:model,work:busy ? .submission : hasUnsavedChanges ? .poll : nil))
            .alert("Discard unsaved poll changes?",isPresented:$confirmDiscard) {
                Button("Keep editing",role:.cancel) { }
                Button("Discard changes",role:.destructive) { dismiss() }
            } message: { Text("Your unsaved changes to this poll will be discarded.") }
            .onChange(of:draft) { value in if editing == nil,model.connected,model.pollSessionGeneration == session { model.pollDrafts[channelID] = value } }
            .onChange(of:protected) { if !$0 { uncertain = false } }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.pollSessionGeneration) { if $0 != session { dismiss() } }
            .onChange(of:model.selection) { if $0 != channelID { dismiss() } }
            .onChange(of:model.selectedChannel?.encrypted) { if $0 != false { dismiss() } }
            .onAppear { if editing == nil { refreshRecovery() };if !partial { questionFocused = true } }
            .task(id: model.accountGeneration) { await model.loadSchedulingClock() }
            .sheet(isPresented:$reviewingAttempt) { NativePollCreationRecoveryView(model:model,channelID:channelID) }
            .onDisappear { task?.cancel();task = nil }
            .fileImporter(isPresented:$chooseLocal,allowedContentTypes:[.data]) { result in
                guard model.pollSessionGeneration == session,model.selection == channelID,!busy,!uncertain else { return }
                do { model.pollAttachments[channelID] = .local(try ChatPollLocalFile(result.get()));failure = nil }
                catch { if (error as NSError).code != NSUserCancelledError { failure = error.localizedDescription } }
            }
            .sheet(isPresented:$chooseNAS) {
                NativeNASFilePicker(model:model,inThread:false,destination:.poll) { selection in
                    guard selection.accountGeneration == session,selection.channelID == channelID,selection.files.count == 1,
                          model.pollSessionGeneration == session,model.selection == channelID,!busy,!uncertain,let file = selection.files.first else { return }
                    model.pollAttachments[channelID] = .nas(file);failure = nil
                }
            }
    }
    private func refreshRecovery() {
        do { try model.refreshPollCreationRecovery(channelID:channelID);failure = nil;if !protected { uncertain = false } }
        catch { failure = error.localizedDescription }
    }
    private func addChoice() {
        let choice = ChatPollDraftChoice(text:"")
        draft.choices.append(choice);focusedChoice = choice.id
    }
    private func continueChoice(after id:UUID) {
        guard let index = draft.choices.firstIndex(where:{ $0.id == id }) else { return }
        if index + 1 < draft.choices.count { focusedChoice = draft.choices[index + 1].id }
        else if !draft.choices[index].text.isEmpty { addChoice() }
    }
    private func submit() {
        guard !busy,!uncertain,!protected,model.pollSessionGeneration == session else { return }
        let submittedAt = Date(), submittedDraft = draft, attachment = model.pollAttachments[channelID]
        busy = true;failure = nil
        task = Task {
            do {
                guard model.pollSessionGeneration == session, model.selection == channelID else { throw CancellationError() }
                if let editing { _ = try await model.updatePoll(editing.post,action:.edit(submittedDraft),submittedAt:submittedAt) }
                else { _ = try await model.createPoll(submittedDraft,attachment:attachment,submittedAt:submittedAt) }
                guard !Task.isCancelled,model.pollSessionGeneration == session else { return }
                busy = false;task = nil;saved();dismiss()
            } catch {
                guard model.pollSessionGeneration == session else { return }
                if Task.isCancelled {
                    // Stopped before anything was sent, so there is nothing to look for in the conversation.
                    if (error as? ChatPollCreationFailure)?.knownUnsent == true { uncertain = false;failure = "Stopped. The poll was not created." }
                    return
                }
                busy = false;task = nil
                if let error = error as? ChatPollCreationFailure { uncertain = !error.knownUnsent;failure = error.message }
                else if let error = error as? ChatPollError { failure = error.message }
                else if let error = error as? ChatAPIError, case .server = error { failure = error.message() + " Your draft is kept." }
                else if editing != nil { failure = NativeLocalizedStrings.text("Could not confirm this poll change. Refresh before trying again.") }
                else { uncertain = true;failure = "Delivery could not be confirmed. Check the conversation before creating another poll. Your draft is kept." }
            }
        }
    }
}
