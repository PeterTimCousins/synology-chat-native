import AppKit
import SwiftUI

private struct NativeMessageEditReviewView: View {
    @ObservedObject var model: NativeChatPreviewModel
    let review: NativeChatPreviewModel.MessageEditReview
    let draft: String
    let finish: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review updated message").font(.headline)
            if let text = model.reviewedMessageText(review) {
                HStack(alignment: .top, spacing: 16) {
                    version("Updated message", text)
                    version("Your draft", draft)
                }
                Text("Save changes will replace the version shown here with your draft.")
                    .font(.callout).foregroundColor(NativeChatColors.muted)
                HStack {
                    Spacer()
                    Button("Back") { finish(false) }.keyboardShortcut(.cancelAction)
                    Button("Continue with my draft") { finish(true) }.buttonStyle(NativeSendButtonStyle())
                }
            } else {
                Text("This version is no longer available for review.")
                HStack { Spacer(); Button("Close") { finish(false) }.keyboardShortcut(.cancelAction) }
            }
        }.padding(20).frame(width: 580)
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance()
    }

    private func version(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            ScrollView {
                Group {
                    if text.isEmpty { Text("No text").italic().foregroundColor(NativeChatColors.muted) }
                    else { Text(verbatim: ChatMentions.named(text, names: model.mentionNames)).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .background(NativeChatColors.surface, in: RoundedRectangle(cornerRadius: 6))
        }.frame(maxWidth: .infinity).frame(height: 175)
    }
}

struct NativeMessageRow: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    var showsReplyAction = true
    var isContinuation = false
#if DEBUG
    var fixtureShowActions = false
#endif
    @Environment(\.nativeContainedMessageActions) private var containedMessageActions
    @Environment(\.nativeMessageEditorHostingChanged) private var editorHostingChanged
    @State private var editorOwner = UUID()
    @State private var editFocused = false
    @State private var editTarget = NativeComposerText.EditorTarget()
    @State private var showingEditEmoji = false
    private enum ActionFocus:Hashable { case more,reaction,reply,save }
    @FocusState private var focusedAction:ActionFocus?
    private var actionsFocused:Bool { focusedAction != nil }
    @State private var hovered = false
    private var editing: Bool { model.activeMessageEditor == editorOwner }
    @State private var editedText: String?
    @State private var originalEditText: String?
    @State private var editReview: NativeChatPreviewModel.MessageEditReview?
    @State private var discardSession: UUID?
    @State private var editSelection = NSRange(location:0,length:0)
    @State private var resumedEditHeight: CGFloat?
    @State private var working = false
    @State private var deletionReview: NativeChatPreviewModel.MessageDeletionReview?
    @State private var deletingMessage = false
    @State private var editingSnippet = false
    @State private var showingReactions = false
    @State private var addedHashtagDestination: NativeHashtagDestination?
    @State private var showingPostHashtags = false
    private enum ParticipantDetails: Hashable, Identifiable {
        case reactions(String?)
        case readStatus(unread: Bool)
        var id: Self { self }
    }
    @State private var participantDetails: ParticipantDetails?
    @State private var inlineLinks: [NativeInlineLink] = []
    @State private var requestedLink: NativeInlineLink?
    @State private var forwardSource: ChatPost?
    @State private var showingReminder = false
    @State private var profileUserID: Int64?

    private var compact: Bool { isContinuation && !editing }
    private var compactActionSpace:CGFloat {
        // Per-message native hosts cannot route input outside their own bounds.
        // Reserve a stable lane, avoiding text reflow when the actions appear.
        if containedMessageActions { return 132 }
        return 40
    }
    private var actionToolbarOffset:CGFloat {
        if compact && containedMessageActions { return 0 }
        return compact && quickActionsVisible ? -34 : -6
    }
    private var rowDescription: String { post.isReplyNotice ? NativeLocalizedStrings.text("Thread reply") : authorName }
    private var authorName: String { model.authorLabel(post.displayAuthorID) }

    init(post: ChatPost, model: NativeChatPreviewModel, showsReplyAction: Bool = true, isContinuation: Bool = false) {
        self.post = post
        self.model = model
        self.showsReplyAction = showsReplyAction
        self.isContinuation = isContinuation
        // A row that is loaded again has the height of its editor from its first layout. A later change would move the timeline.
        guard let parked = model.parkedMessageEdit(postID: post.id, inThread: !showsReplyAction) else { return }
        _editorOwner = State(initialValue: parked.owner)
        _originalEditText = State(initialValue: parked.original)
        _editedText = State(initialValue: parked.text)
        _editSelection = State(initialValue: parked.selection)
        _resumedEditHeight = State(initialValue: parked.editorHeight)
    }

#if DEBUG
    /// Seed the real editor's existing state for hidden integration checks.
    /// This does not invoke or verify the menu's edit-authorisation path.
    func fixtureEditor(_ fixture:NativeMessageEditorFixture)->Self {
        var value = self
        value._editorOwner = State(initialValue:fixture.owner)
        value._editedText = State(initialValue:fixture.text)
        value._originalEditText = State(initialValue:model.messageText(post))
        return value
    }
#endif

    private var rowContent: some View {
        HStack(alignment: .top, spacing: 12) {
            if post.isReplyNotice {
                Image(systemName: "bubble.left.and.bubble.right")
                    .foregroundColor(NativeChatColors.muted).frame(width: 32, height: 22)
                    .help(createdTimestamp).accessibilityHidden(true)
            } else if compact && !showsReplyAction {
                Color.clear.frame(width: 32, height: 20).accessibilityHidden(true)
            } else if compact {
                Text(model.formattedDate(post.date,timeOnly:true))
                    .font(.system(size:9)).foregroundColor(NativeChatColors.muted)
                    .lineLimit(1).minimumScaleFactor(0.7).frame(width:32,height:20)
                    .opacity(hovered || actionsFocused ? 1 : 0)
                    .help(createdTimestamp)
                    .accessibilityLabel(rowDescription + ", " + createdTimestamp)
            } else {
                NativeUserIdentity(model:model,userID:post.displayAuthorID,showsPresence:true)
            }
            VStack(alignment: .leading, spacing: 7) {
            if !post.isReplyNotice {
                if !compact { authorHeader }
                else if !showsReplyAction { headerTime }
            }
            VStack(alignment:.leading,spacing:7) {
            if post.hasDeletedSource(in: model.deletedPostIDs) && (!editing || editedText == nil) {
                Text("Message deleted").italic().foregroundColor(NativeChatColors.muted)
            } else if editing, let initial = editedText {
                // Opening a row from a menu can publish the edit owner before
                // SwiftUI presents its initial text. Mount the populated draft
                // so the original message never becomes the first undo step.
                let session = model.messageEditorSession(owner: editorOwner)
                let draft = Binding(get: { editedText ?? initial }, set: { value in
                    guard editing, editedText != nil, model.messageEditorSession(owner: editorOwner) == session else { return }
                    editedText = value
                })
                if post.type == "file" { NativeMessageFileContent(post: post, model: model) }
                // SwiftUI TextEditor.disabled leaves its AppKit first responder
                // editable. The shared native control locks NSTextView itself,
                // so keys typed during a pending save cannot be silently lost.
                NativeAutocompleteComposer(model: model, channelID: post.channel_id,
                    rootID: showsReplyAction ? nil : model.threadRoot?.id,
                    edit: .init(owner: editorOwner, session: session, cancel: { requestCancel(session: session) }),
                    text: draft, selection: $editSelection, focused: $editFocused, label: "Edit message",
                    help: "Edit this message. Command-Return saves; Escape cancels.", minimumHeight: 70, maximumHeight: 140, automaticallySizes: true, initialHeight: resumedEditHeight,
                    onSubmit: { saveEdit(draft.wrappedValue, session: session) }, editorTarget: editTarget)
                    .disabled(working || deletingMessage || model.isSavingMessageEdit)
                    .onAppear { if !editIsOutOfView { editFocused = true } }
                    .background { if editIsOutOfView { NativeParkedEditVisibility(shown: resumeParkedEdit).allowsHitTesting(false) } }
                NativeMessageLengthNotice(text: draft.wrappedValue)
                if model.editedMessageWasDeleted(owner: editorOwner) {
                    Text("This message was deleted. You can copy your edited text before cancelling.")
                        .font(.callout).foregroundColor(NativeChatColors.warning)
                } else if let review = model.reviewUpdatedMessage(owner: editorOwner) {
                    Button("Review updated message") {
                        guard mayCancel(session: review.id), NativeComposerText.allowsComposerAction else { return }
                        editReview = review
                    }.buttonStyle(NativeDialogButtonStyle())
                } else if !working, model.timeToChangePassed(post) {
                    Text("The time allowed for changing this message has passed. You can copy your edited text before cancelling.")
                        .font(.callout).foregroundColor(NativeChatColors.warning)
                } else if !working, !model.canEditOrDeleteMessage(post) {
                    Text("Editing is unavailable with the current permissions or connection.").font(.callout).foregroundColor(NativeChatColors.muted)
                }
                HStack {
                    NativeEditorButton(.emoji) {
                        guard mayCancel(session: session), model.canEditOrDeleteMessage(post),
                              NativeComposerText.allowsComposerAction else { return }
                        showingEditEmoji = true
                    }
                    .fixedSize()
                    .disabled(!mayCancel(session: session) || !model.canEditOrDeleteMessage(post))
                    .popover(isPresented: $showingEditEmoji) {
                        NativeReactionPicker(title: "Insert emoji", preferences: model.emojiPreferences) { kind in
                            guard showingEditEmoji, let session, mayCancel(session: session),
                                  model.canEditOrDeleteMessage(post), let editedText,
                                  editTarget.insert(kind, into: editedText) else { return }
                            model.emojiPreferences.record(kind)
                        }
                    }
                    .onChange(of: showingEditEmoji) { open in
                        if mayCancel(session: session) { editTarget.followPicker(open: open, $editFocused) }
                    }
                    Button("Cancel") { requestCancel(session: session) }
                        .buttonStyle(NativeDialogButtonStyle())
                        .keyboardShortcut(editFocused ? nil : .cancelAction)
                        .disabled(working || deletingMessage)
                    Button(working ? "Saving…" : "Save changes") {
                        saveEdit(draft.wrappedValue, session: session)
                    }
                    .buttonStyle(NativeSendButtonStyle(compact: true))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(working || deletingMessage || !model.canEditOrDeleteMessage(post) || !ChatMessageText.isAllowed(draft.wrappedValue))
                    NativeEditorButton(.delete(pending: deletingMessage)) {
                        guard mayCancel(session: session), NativeComposerText.allowsComposerAction else { return }
                        deletionReview = model.reviewMessageDeletion(post, inThread: !showsReplyAction)
                    }
                    .fixedSize()
                    .disabled(working || deletingMessage || !model.canEditOrDeleteMessage(post))
                }
                .alert("Discard unsaved message changes?", isPresented: Binding(
                    get: { discardSession != nil },
                    set: { if !$0 { discardSession = nil } }
                ), presenting: discardSession) { reviewedSession in
                    Button("Keep Editing", role: .cancel) {
                        guard mayCancel(session: reviewedSession) else { return }
                        editFocused = true
                    }
                    Button("Discard Changes", role: .destructive) {
                        guard mayCancel(session: reviewedSession) else { return }
                        model.endMessageEditing(owner: editorOwner)
                    }
                }
            } else {
                forwardedHeader
                if post.type == "file" { NativeMessageFileContent(post: post, model: model) }
                if post.type == "system" {
                    if let reference = post.noticeReference, model.canReadNotice(post, reference: reference) {
                        NativeReferencedMessage(model: model, notice: post, reference: reference, account: model.accountGeneration)
                            .id(reference).id(model.accountGeneration)
                    } else if let response = post.system_props?.commandResponse {
                        NativeMessageText(post: post, textOverride: response, model: model)
                    } else {
                        Text(model.systemEventText(post)).foregroundColor(NativeChatColors.muted)
                        if model.offersEncryptionSetup(post) { NativeEncryptionSetupNotice(model: model) }
                    }
                } else if post.type == "vote" {
                    NativePollCard(post:post,model:model)
                } else if post.type == "sticker", let name = model.stickerName(post) {
                    NativeStickerImage(assets: model.stickers, name: name, size: 160)
                } else if !post.message.isEmpty {
                    NativeMessageText(post: post, model: model, requestedLink: $requestedLink, inThread: !showsReplyAction, mentionProfile: $profileUserID)
                        .onPreferenceChange(NativeInlineLinksPreference.self) { inlineLinks = $0 }
                        .onDisappear { inlineLinks = []; requestedLink = nil }
                }
                NativeMessageSafetyNotice(post: post)
                NativeBotAttachmentsView(post: post, model: model)
                ForEach(model.linkPreviews(for: post)) { preview in
                    NativeLinkPreviewCard(post: post, item: preview, model: model)
                }
                if post.message.isEmpty, !["system", "vote", "sticker", "file"].contains(post.type), model.botAttachments(for: post).isEmpty {
                    Text("Conversation event").font(.callout).foregroundColor(NativeChatColors.muted)
                }
                if compact, post.isPinned || post.is_star == true || post.editedDate != nil {
                    HStack(spacing: 8) {
                        editedLabel
                        if post.isPinned { Label("Pinned",systemImage:"pin.fill") }
                        if post.is_star == true { Label("Saved",systemImage:"bookmark.fill") }
                    }.font(.caption2).foregroundColor(NativeChatColors.muted)
                }
                if model.canViewPostHashtags(post), let tags = post.hashtags_additional, !tags.isEmpty {
                    NativeReactionFlow {
                        ForEach(tags.filter { ChatHashtags.valid($0.hashtag) }) { tag in
                            addedHashtagButton(tag)
                        }
                    }
                }
                if let reactions = post.reactions, !reactions.isEmpty {
                    let groups = ChatReactionDetails(reactions).groups
                    if !groups.isEmpty {
                        NativeReactionFlow {
                            ForEach(groups) { group in reactionChip(group) }
                        }
                    }
                }
                if showsReplyAction, post.type != "system", post.props?.forward?.isReminder != true, (post.comment_count ?? 0) > 0 {
                    let account = model.accountGeneration
                    NativeThreadSummary(model: model, post: post) {
                        Task {
                            guard model.accountGeneration == account else { return }
                            await model.openThread(post)
                        }
                    }
                }
                if deletingMessage {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Deleting…") }
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).accessibilityElement(children: .combine)
                }
            }
            }.backgroundPreferenceValue(NativeDisplayedReplyKey.self) { reply in
                if containedMessageActions {
                    NativeMessageBodyOrigin(postID: post.id, displayedReply: reply) { messageCommands }.allowsHitTesting(false)
                }
            }
        }
        .modifier(NativeMessageActionSpace(space: compact ? compactActionSpace : 0))
        }
    }

    private var presentedRow: some View {
        rowContent
        .font(.system(size: 14))
        .padding(.horizontal,8).padding(.vertical,compact ? 2 : 6)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background {
            ZStack {
                if hovered && !editing { NativeChatColors.messageHover }
                if let start = model.jumpHighlightStart(for: post, inThread: !showsReplyAction) {
                    NativeMessageJumpHighlight(start: start)
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle(cornerRadius:8))
        .overlay(alignment:.topTrailing) {
            if !editing {
                if compact, hasControlsAtTop {
                    GeometryReader { row in
                        positionedToolbar(moreOnly: row.size.width < NativeMessageActionSpace.narrowRow)
                            .frame(maxWidth:.infinity,alignment:.trailing)
                    }
                } else { positionedToolbar(moreOnly: false) }
            }
        }
        .contentShape(Rectangle())
        .background { NativeMessageHoverTracking(hovered: $hovered) }
        .popover(isPresented:$showingReactions) {
            NativeReactionPicker(preferences:model.emojiPreferences) { kind in
                showingReactions = false
                Task { await model.toggleReaction(post,kind:kind) }
            }
        }
        .accessibilityElement(children:.contain)
        .accessibilityLabel(rowDescription + ", " + createdTimestamp)
        .modifier(NativeStandaloneMessageMenu(enabled: !containedMessageActions) { messageActions })
        .modifier(NativeUserProfilePresentation(model: model, userID: profileUserID ?? post.displayAuthorID,
            showing: Binding(get: { profileUserID != nil }, set: { if !$0 { profileUserID = nil } })))
        .sheet(item: $addedHashtagDestination) { tag in NativeMessageSearchView(model: model, hashtag: tag.name, fixedChannelID: tag.channelID) }
        .sheet(isPresented: $showingPostHashtags) { NativePostHashtagsView(model: model, post: post) }
        .sheet(item: $participantDetails) { destination in
            switch destination {
            case .reactions(let reaction):
                NativeReactionDetailsView(model: model, post: post, initialReaction: reaction)
            case .readStatus(let unread):
                NativeMessageReadStatusView(model: model, post: post, initialUnread: unread)
            }
        }
        .sheet(isPresented:$showingReminder) { NativeReminderEditor(model:model,post:post) }
        .sheet(item: $forwardSource) { source in NativeForwardMessageView(model: model, post: source) }
    }

    var body: some View {
        let request = model.editRequest(inThread: !showsReplyAction)
        let target = request?.postID == post.id ? request : nil
        presentedRow
        .task(id: target?.id) {
            guard let target, !Task.isCancelled,
                  model.claimComposerEdit(target, post: post, inThread: !showsReplyAction) else { return }
            openMessageEditor()
        }
        .onAppear {
            restoreParkedEdit()
            if editing { editorHostingChanged?(editorOwner,true) }
        }
        .onChange(of: editing) { active in
            guard editing == active else { return }
            if !active { editedText = nil; originalEditText = nil; editReview = nil; discardSession = nil; showingEditEmoji = false; editFocused = false }
            editorHostingChanged?(editorOwner,active)
        }
        .onChange(of: model.connected) { connected in if !connected { showingReactions = false; addedHashtagDestination = nil; profileUserID = nil } }
        .onChange(of: model.accountGeneration) { _ in profileUserID = nil }
        .onDisappear(perform: clearTransientState)
        .sheet(item: $editReview, onDismiss: { if editing { editFocused = true } }) { review in
            NativeMessageEditReviewView(model: model, review: review, draft: editedText ?? "") { useVersion in
                if useVersion {
                    guard mayCancel(session: review.id), let source = model.continueEdit(after: review) else { return }
                    originalEditText = source
                }
                editReview = nil
            }
        }
        .sheet(isPresented: $editingSnippet) { NativeSnippetComposer(model: model, channelID: post.channel_id, rootID: post.isReply ? post.thread_id : nil, editing: post) }
        .sheet(item: $deletionReview) { review in
            NativeMessageDeletionView(review: review, model: model) { acknowledged in
                deletionReview = nil
                guard let acknowledged else {
                    if editing { editFocused = true }
                    return
                }
                deletingMessage = true
                Task {
                    await model.delete(review, includingReplies: acknowledged)
                    deletingMessage = false
                    if editing { editFocused = true }
                }
            }
            .id(review.id)
        }
    }

    private func openMessageEditor() {
        guard !model.isEditingMessage, post.file_props?.is_snippet != true, model.canEditOrDeleteMessage(post) else { return }
        let original = model.messageText(post)
        originalEditText = original
        editedText = original
        editSelection = NSRange(location: original.utf16.count, length: 0)
        resumedEditHeight = nil
        model.beginMessageEditing(owner: editorOwner, post: post, unsavedText: unsavedText)
        editorHostingChanged?(editorOwner, true)
    }

    private var unsavedText: () -> String? {
        let draft = $editedText
        let baseline = $originalEditText
        let target = editTarget
        return {
            guard let text = target.markedSource ?? draft.wrappedValue, let original = baseline.wrappedValue,
                  !text.utf8.elementsEqual(original.utf8) else { return nil }
            return text
        }
    }

    /// The timeline loads rows before they can be seen. Until then the edit stays parked, with its notice.
    private var editIsOutOfView: Bool { model.parkedMessageEdit?.owner == editorOwner }

    /// For a row whose own state was created before the edit was parked.
    private func restoreParkedEdit() {
        guard let parked = model.parkedMessageEdit(postID: post.id, inThread: !showsReplyAction),
              editorOwner != parked.owner || editedText == nil else { return }
        editorOwner = parked.owner
        originalEditText = parked.original
        editedText = parked.text
        editSelection = parked.selection
        resumedEditHeight = parked.editorHeight
    }

    private func resumeParkedEdit() {
        let requested = model.parkedEditScrollRequest != nil
        guard model.takeParkedMessageEdit(owner: editorOwner) else { return }
        model.resumeMessageEditing(owner: editorOwner, unsavedText: unsavedText)
        if requested { editFocused = true } else { editTarget.reclaimKeyboard($editFocused) }
    }

    /// The virtual readers keep the row of an open editor. The standard one unloads it when it scrolls away.
    private func parksEdit() -> Bool {
        guard editorHostingChanged == nil, editing, let text = editTarget.markedSource ?? editedText, let original = originalEditText else { return false }
        return model.parkMessageEdit(.init(owner: editorOwner, postID: post.id, inThread: !showsReplyAction, text: text, original: original, selection: editSelection, editorHeight: editTarget.fieldHeight))
    }

    private func saveEdit(_ text: String, session: UUID?) {
        guard let session, mayCancel(session: session), NativeComposerText.allowsComposerAction,
              model.canEditOrDeleteMessage(post), ChatMessageText.isAllowed(text) else { return }
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if empty, post.file_props?.name?.isEmpty != false {
            deletionReview = model.reviewMessageDeletion(post, inThread: !showsReplyAction)
            return
        }
        // Outer spaces and blank lines are never sent, so changing only those saves nothing.
        if !model.editMayHaveBeenSaved(owner: editorOwner), let originalEditText, ChatMessageText.outgoing(text).utf8.elementsEqual(ChatMessageText.outgoing(originalEditText).utf8) {
            model.endMessageEditing(owner: editorOwner)
            return
        }
        working = true
        let owner = editorOwner
        Task {
            if await model.edit(post, text: empty ? "" : text, owner: owner, session: session),
               model.messageEditorSession(owner: owner) == session {
                model.endMessageEditing(owner: owner)
            }
            working = false
        }
    }

    private func mayCancel(session: UUID?) -> Bool {
        editing && model.messageEditorSession(owner: editorOwner) == session && !working && !deletingMessage && !model.isSavingMessageEdit
    }

    private func requestCancel(session: UUID?) {
        guard mayCancel(session: session), NativeComposerText.allowsComposerAction,
              discardSession == nil, let editedText, let originalEditText else { return }
        if editedText.utf8.elementsEqual(originalEditText.utf8) {
            model.endMessageEditing(owner: editorOwner)
        } else {
            discardSession = session
        }
    }

    private func clearTransientState() {
        let parked = parksEdit()
        profileUserID = nil
        showingReminder = false
        forwardSource = nil
        addedHashtagDestination = nil
        showingPostHashtags = false
        participantDetails = nil
        showingReactions = false
        showingEditEmoji = false
        editFocused = false
        // The list can bring back this same row. With a parked edit it then has its text and height from the first layout.
        if parked { resumedEditHeight = editTarget.fieldHeight ?? resumedEditHeight } else { editedText = nil; originalEditText = nil }
        editReview = nil
        discardSession = nil
        if !parked { model.endMessageEditing(owner: editorOwner) }
        editorHostingChanged?(editorOwner,false)
    }

    private var reminderSourceCommand: NativeMessageCommands.Command {
        .init(title: "Open original message", enabled: model.canOpenReminderSource(post)) {
            model.openReminderSource(post)
        }
    }

    @ViewBuilder private var forwardedHeader: some View {
        if let origin = post.props?.forward {
            if origin.isReminder {
                HStack {
                    Label("Reminder",systemImage:"bell.badge")
                    let action = reminderSourceCommand
                    Button(LocalizedStringKey(action.title), action: action.perform).buttonStyle(NativeLinkButtonStyle())
                        .disabled(!action.enabled)
                }.font(.caption).foregroundColor(NativeChatColors.muted)
                HStack {
                    Text("Message from " + (model.names[origin.origin_user_id] ?? "a member"))
                    if let date = origin.originDate { Text("· " + model.formattedDate(date)) }
                }.font(.caption).foregroundColor(NativeChatColors.muted)
            } else {
                Label("Forwarded from " + (model.names[origin.origin_user_id] ?? "a member"),systemImage:"arrowshape.turn.up.right")
                    .font(.caption).foregroundColor(NativeChatColors.muted)
            }
        }
    }
    private func addedHashtagButton(_ tag: ChatAdditionalHashtag) -> some View {
        let author = tag.user_id.flatMap { model.names[$0] } ?? "Unknown user"
        let tooltip = "Added by " + author
        return Button("#" + tag.hashtag) {
            addedHashtagDestination = NativeHashtagDestination(name: tag.hashtag, channelID: post.channel_id)
        }
        .buttonStyle(.plain).font(.caption).foregroundColor(NativeChatColors.accent)
        .help(tooltip)
        .accessibilityLabel("Browse added hashtag " + tag.hashtag)
    }
    private var createdTimestamp: String { model.formattedDate(post.date, includingSeconds: true) }

    @ViewBuilder private var editedLabel: some View {
        if let date = post.editedDate {
            let timestamp = model.formattedDate(date, includingSeconds: true)
            Text("edited").help(timestamp).accessibilityValue(Text(verbatim: timestamp))
        }
    }

    private var headerTime: some View {
        Text(verbatim: showsReplyAction ? model.formattedDate(post.date, timeOnly: true) : model.threadPostTime(post.date))
            .font(.system(size: 11)).foregroundColor(NativeChatColors.muted).fixedSize()
            .help(createdTimestamp).accessibilityLabel(createdTimestamp)
    }

    private var authorHeader: some View {
        HStack(spacing: 10) {
            NativeUserIdentity(model:model,userID:post.displayAuthorID,showsName:true,showsAvatar:false)
            headerTime
            editedLabel.font(.caption2).foregroundColor(NativeChatColors.muted).fixedSize()
            if post.isPinned {
                Image(systemName:"pin.fill").font(.system(size:11)).foregroundColor(NativeChatColors.muted)
                    .accessibilityLabel("Pinned message").help("Pinned in this conversation")
            }
            if post.is_star == true {
                Image(systemName:"bookmark.fill").font(.system(size:11)).foregroundColor(NativeChatColors.muted)
                    .accessibilityLabel("Saved message").help("Saved in your collection")
            }
            Spacer(minLength: 0)
        }.lineLimit(1).modifier(NativeMessageActionSpace(space: 132))
    }

    private var quickActionsVisible:Bool {
#if DEBUG
        if fixtureShowActions { return true }
#endif
        return hovered || actionsFocused || showingReactions
    }
    /// A card or code box starts with its own buttons at the right, such as Save or Copy.
    private var hasControlsAtTop: Bool {
        (post.type == "file" && post.file_props != nil && post.file_props?.is_image != true) || post.message.hasPrefix("```")
    }
    private func positionedToolbar(moreOnly: Bool) -> some View {
        messageToolbar(moreOnly: moreOnly).background {
#if DEBUG
            NativeMessageActionMarker(postID:post.id,kind:"toolbar")
#endif
        }.padding(.trailing,4).offset(y:actionToolbarOffset)
    }
    /// In a narrow row the other buttons would cover the controls of a card. They stay in the menu.
    private func messageToolbar(moreOnly: Bool) -> some View {
        HStack(spacing:2) {
            if quickActionsVisible, !moreOnly, post.type != "system",post.props?.forward?.isReminder != true {
                Button { showingReactions = true } label: { Image(systemName:"face.smiling") }
                    .buttonStyle(NativeMessageQuickActionStyle()).help("Add a reaction")
                    .focused($focusedAction,equals:.reaction)
                    .accessibilityLabel("React to message from " + authorName).disabled(!model.canChange(post))
                if showsReplyAction {
                    Button { Task { guard !model.isEditingMessage else { return };await model.openThread(post) } } label: { Image(systemName:"bubble.right") }
                        .buttonStyle(NativeMessageQuickActionStyle()).help("Reply in thread").accessibilityLabel("Reply in thread")
                        .focused($focusedAction,equals:.reply).disabled(model.isEditingMessage || !model.canOpenOrStartThread(post))
                }
                Button { Task { await model.setBookmark(post,enabled:post.is_star != true) } } label: {
                    Image(systemName:post.is_star == true ? "bookmark.fill" : "bookmark")
                }.buttonStyle(NativeMessageQuickActionStyle())
                    .focused($focusedAction,equals:.save)
                    .foregroundColor(post.is_star == true ? NativeChatColors.accent : NativeChatColors.muted)
                    .help(post.is_star == true ? "Remove from saved messages" : "Save message")
                    .accessibilityLabel(post.is_star == true ? "Remove from saved messages" : "Save message")
                    .disabled(!model.canAct(on:post))
            }
            actionsMenu.frame(width:28,height:28)
                .background {
#if DEBUG
                    NativeMessageActionMarker(postID:post.id,kind:"more")
#endif
                }
        }.padding(3)
            .background(quickActionsVisible ? NativeChatColors.surface : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius:8))
            .overlay(RoundedRectangle(cornerRadius:8).stroke(quickActionsVisible ? NativeChatColors.separator : Color.clear))
            .shadow(color:.black.opacity(quickActionsVisible ? 0.12 : 0),radius:3,y:2)
    }

    private func reactionChip(_ group: ChatReactionDetails.Group) -> some View {
        let kind = ChatReactionKind(rawValue: group.id)
        let actors = group.userIDs.map { userID in
            let name = model.names[userID] ?? "User \(userID)"
            return userID == model.userID ? name + " (You)" : name
        }.joined(separator: ", ")
        let includesMe = model.userID.map(group.userIDs.contains) ?? false
        let enabled = kind == nil ? model.canViewReactionDetails(post) : model.canChange(post)
        let title = kind?.displayName ?? group.id
        let account = model.accountGeneration
        let showDetails = {
            guard model.accountGeneration == account, model.canViewReactionDetails(post) else { return }
            participantDetails = .reactions(group.id)
        }
        return HStack(spacing: 4) {
            if let kind { Text(kind.emoji) }
            else { NativeStickerImage(assets: model.stickers, name: group.id, size: 22) }
            Text("\(group.userIDs.count)")
        }
        .font(.system(size: 12, weight: .medium)).padding(.horizontal, 8).padding(.vertical, 4)
        .background(includesMe ? NativeChatColors.selected : NativeChatColors.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityHidden(true)
        .overlay {
            NativeReactionButton(label: title + ", " + NativeLocalizedStrings.count("%lld reactions", Int64(group.userIDs.count)),
                                 participants: actors, toolTip: actors + " reacted with " + title,
                                 selected: includesMe, enabled: enabled, canViewDetails: model.canViewReactionDetails(post),
                                 togglesReaction: kind != nil, activate: {
                guard model.accountGeneration == account else { return }
                if let kind {
                    guard model.canChange(post) else { return }
                    Task { await model.toggleReaction(post, kind: kind) }
                } else { showDetails() }
            }, showDetails: showDetails)
        }
        .background {
#if DEBUG
            NativeMessageActionMarker(postID:post.id,kind:"reaction:"+group.id)
#endif
        }
    }

    private var actionsMenu: some View {
        Menu { messageActions } label: {
            Image(systemName:"ellipsis").font(.system(size:13,weight:.semibold)).foregroundColor(NativeChatColors.muted)
                .accessibilityLabel(post.isReplyNotice ? NativeLocalizedStrings.object("Thread reply actions, %@", model.formattedDate(post.date)) : "Message actions for " + authorName + ", " + model.formattedDate(post.date))
        }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(NativeChatColors.muted)
            .focused($focusedAction,equals:.more)
            // Not fully clear, because the system then also hides it from VoiceOver.
            .opacity(quickActionsVisible ? 1 : 0.01)
    }

    private var messageActions: some View { messageCommands.items }

    private var hasAttachmentActions: Bool {
        (post.type == "file" && post.file_props != nil) || model.canReadPollAttachment(post)
    }

    private var attachmentCommand: NativeMessageCommands.Command? {
        guard hasAttachmentActions else { return nil }
        if post.type == "vote", post.file_props?.is_image == true {
            return .init(title: "Open image") { model.openPollImage(post) }
        }
        if model.canOpenTimelineImage(post) {
            return .init(title: "Open image") { model.openImage(post) }
        }
        guard model.canPreviewDocument(post) else { return nil }
        if post.type == "file", post.file_props?.is_snippet == true {
            guard model.canReadSnippet(post) else { return nil }
            return .init(title: "Open full snippet") { model.openDocumentPreview(post) }
        }
        return .init(title: "Preview attachment") { model.openDocumentPreview(post) }
    }

    private var attachmentCopyCommand: NativeMessageCommands.Command? {
        guard post.type == "file", post.file_props?.is_image == true else { return nil }
        return .init(title: "Copy image", enabled: model.canCopyImage(post) && model.imageCopy?.postID != post.id) { Task { await model.copyImage(post) } }
    }

    private var attachmentSaveCommand: NativeMessageCommands.Command? {
        guard hasAttachmentActions else { return nil }
        if model.downloading.contains(post.id),
           let record = model.downloadHistory.first(where: { $0.postID == post.id && $0.state.active }) {
            return .init(title: "Cancel save", operationID: record.id) {
                model.cancelDownload(postID: post.id, matching: record.id)
            }
        }
        return .init(title: "Save attachment", enabled: model.canStartSavingAttachment(post)) {
            Task { await model.saveAttachment(post) }
        }
    }

    private var messageCommands: NativeMessageCommands {
        if post.isReplyNotice || (post.type == "system" && post.system_props?.event == "thread.create") {
            let reference = post.noticeReference
            let account = model.accountGeneration
            let readable = reference.map { model.canReadNotice(post, reference: $0) } == true
            let open = NativeMessageCommands.Command(title: post.isReplyNotice ? "Show reply in thread" : "Open thread",
                                                     enabled: readable && !model.isEditingMessage) {
                guard let reference else { return }
                Task { @MainActor in
                    do { try await model.openNoticeSource(nil, notice: post, reference: reference, account: account) }
                    catch is CancellationError {} catch {
                        guard account == model.accountGeneration, model.canReadNotice(post, reference: reference) else { return }
                        model.error = (error as? ChatTransferError)?.message ?? NativeLocalizedStrings.text("Could not open the thread. Try again.")
                    }
                }
            }
            let copy = NativeMessageCommands.Command(title: "Copy message", enabled: readable) {
                guard let reference, account == model.accountGeneration else { return }
                let clipboard = NSPasteboard.general.changeCount
                Task { @MainActor in
                    do {
                        let source = try await model.resolveNotice(post, reference: reference)
                        // Something copied while this was loading is newer.
                        guard account == model.accountGeneration, model.canReadNotice(post, reference: reference),
                              NSPasteboard.general.changeCount == clipboard else { return }
                        let text = post.systemEventText(names: model.names, replyAuthorID: source?.creator_id)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } catch is CancellationError {} catch {
                        guard account == model.accountGeneration, model.canReadNotice(post, reference: reference) else { return }
                        model.error = NativeLocalizedStrings.text("Could not load the message. Try again.")
                    }
                }
            }
            return NativeMessageCommands(links: [], openLink: { _ in }, commands: [open, copy])
        }
        let account = model.accountGeneration
        let isReminder = post.props?.forward?.isReminder == true
        typealias Command = NativeMessageCommands.Command
        var notice: [Command] = [], write: [Command] = [], organise: [Command] = [], details: [Command] = [], delete: [Command] = []
        if model.offersEncryptionSetup(post), !model.hasEncryptionKeyPair {
            notice.append(.init(title: "Set up encryption…", enabled: model.canSetUpEncryptionFromNotice) { model.requestEncryptionSetup() })
        }
        if isReminder { notice.append(reminderSourceCommand) }
        let attachment = [attachmentCommand, attachmentCopyCommand, attachmentSaveCommand].compactMap { $0 }

        if showsReplyAction, !isReminder {
            write.append(.init(title: "Reply in thread", enabled: !model.isEditingMessage && model.canOpenOrStartThread(post)) {
                Task { guard !model.isEditingMessage else { return }; await model.openThread(post) }
            })
        }
        if !isReminder {
            write.append(.init(title: "Add reaction…", enabled: model.canChange(post)) { showingReactions = true })
            write.append(.init(title: "Toggle 👍 reaction", enabled: model.canChange(post)) { Task { await model.toggleThumbsUp(post) } })
        }
        write.append(.init(title: "Copy message", enabled: model.copyableMessageText(for: post) != nil) { model.copyMessage(post, account: account) })
        write.append(.init(title: "Forward message…", enabled: model.canForward(post) && !model.isEditingMessage) { forwardSource = post })
        if model.canEditOrDeleteMessage(post) {
            write.append(.init(title: "Edit message", enabled: !model.isEditingMessage && (post.file_props?.is_snippet != true || model.canEditSnippet(post))) {
                guard !model.isEditingMessage else { return }
                if post.file_props?.is_snippet == true {
                    if model.canEditSnippet(post) { editingSnippet = true }
                } else { openMessageEditor() }
            })
            delete.append(.init(title: "Delete message", destructive: true) {
                deletionReview = model.reviewMessageDeletion(post, inThread: !showsReplyAction)
            })
        }

        organise.append(.init(title: post.is_star == true ? "Remove from saved messages" : "Save message", enabled: model.canAct(on: post)) {
            Task { await model.setBookmark(post, enabled: post.is_star != true) }
        })
        organise.append(.init(title: "Remind me…", enabled: model.canRemind(post)) { showingReminder = true })
        if !post.isReply, model.canBrowsePinsAndFiles(post.channel_id) {
            organise.append(.init(title: post.isPinned ? "Unpin message" : "Pin message", enabled: model.canPin(post)) {
                Task { await model.setPinned(post, enabled: !post.isPinned) }
            })
        }
        if model.pinStateNeedsRefresh.contains(post.id) {
            organise.append(.init(title: "Verify pin state", enabled: !model.pendingMessageActions.contains(post.id)) {
                Task { _ = await model.refreshPinState(post) }
            })
        }
        if model.canViewPostHashtags(post) {
            organise.append(.init(title: "Manage hashtags…") { showingPostHashtags = true })
        }

        if model.canViewReadStatus(post) {
            details.append(.init(title: "Read by…") { participantDetails = .readStatus(unread: false) })
            details.append(.init(title: "Not read by…") { participantDetails = .readStatus(unread: true) })
        }
        details.append(.init(title: "Reaction details…", enabled: model.canViewReactionDetails(post)) {
            participantDetails = .reactions(nil)
        })
        details.append(.init(title: "View author profile…", enabled: model.connected && model.directoryUser(post.displayAuthorID)?.canViewProfile == true) { profileUserID = post.displayAuthorID })
        let commands = NativeMessageCommands.grouped([notice, attachment, write, organise, details, delete])
        return NativeMessageCommands(links: editing ? [] : inlineLinks, openLink: { requestedLink = $0 }, commands: commands, copyLink: { url in
            // The menu may still be open after another account or a lock has taken over.
            guard account == model.accountGeneration, model.canRead(post.channel_id) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        })
    }
}

/// A native control keeps the editor action available to keyboard and accessibility
/// navigation inside the standard reader's lazy scroll view.
private struct NativeEditorButton: NSViewRepresentable {
    enum Kind {
        case emoji
        case delete(pending: Bool)
    }

    let kind: Kind
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ kind: Kind, action: @escaping () -> Void) {
        self.kind = kind
        self.action = action
    }

    final class Button: NSButton {
        var handler: (() -> Void)?
        @objc func performAction() { handler?() }
        // The same look as NativeDialogButtonStyle beside it.
        override var intrinsicContentSize: NSSize {
            let size = super.intrinsicContentSize
            return NSSize(width: ceil(size.width) + (imagePosition == .imageOnly ? 14 : 22), height: 28)
        }
        // A symbol's own margins would make the button taller than its neighbours.
        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
        override func draw(_ dirtyRect: NSRect) {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
            NSColor(NativeChatColors.elevated).withAlphaComponent(isHighlighted ? 0.6 : 1).setFill(); shape.fill()
            NSColor(NativeChatColors.separator).setStroke(); shape.stroke()
            super.draw(dirtyRect)
        }
        override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.4 } }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill() }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.isBordered = false
        button.font = .systemFont(ofSize: 13, weight: .medium)
        button.target = button
        button.action = #selector(Button.performAction)
        if case .emoji = kind {
            let label = NativeLocalizedStrings.text("Insert emoji")
            button.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: label)
            button.imagePosition = .imageOnly
            button.toolTip = label
            button.setAccessibilityLabel(label)
        } else {
            button.hasDestructiveAction = true
            button.contentTintColor = .systemRed
        }
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        if case .delete(let pending) = kind {
            button.title = NativeLocalizedStrings.text(pending ? "Deleting…" : "Delete message")
        }
        button.isEnabled = enabled
        button.handler = action
    }

    static func dismantleNSView(_ button: Button, coordinator: ()) {
        button.handler = nil
    }
}

private struct NativeMessageDeletionView: View {
    let review: NativeChatPreviewModel.MessageDeletionReview
    @ObservedObject var model: NativeChatPreviewModel
    let finish: (Bool?) -> Void
    @State private var acknowledged = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(review.includesReplies ? "Delete this thread?" : "Delete this message?").font(.headline)
            if review.includesReplies {
                Text("Deleting this message also removes every reply in the thread.")
                Toggle("I understand that all replies will be deleted.", isOn: $acknowledged).toggleStyle(.checkbox)
            } else {
                Text("This removes your message from the conversation.")
            }
            let excerpt = model.deletionExcerpt(review)
            if !excerpt.isEmpty {
                Text(verbatim: excerpt).font(.nativeInterface).foregroundColor(NativeChatColors.muted).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if model.timeToChangePassed(review.post) {
                Text("The time allowed for changing this message has passed.").foregroundColor(NativeChatColors.warning)
            }
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(review.includesReplies ? "Delete thread" : "Delete", role: .destructive) { finish(acknowledged) }
                    .disabled(!model.canConfirmMessageDeletion(review) || (review.includesReplies && !acknowledged))
            }.buttonStyle(NativeDialogButtonStyle())
        }
        .padding(24)
        .frame(width: 410, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

#if DEBUG
struct NativeMessageEditorFixture {
    let owner:UUID
    let text:String
}
#endif

struct NativeMessageLengthNotice: View {
    let text: String
    var convertToSnippet:(()->Void)? = nil
    var body: some View {
        if let warning = ChatMessageText.warning(for: text) {
            HStack(alignment:.firstTextBaseline,spacing:12) {
                Text(convertToSnippet == nil ? warning : "Message is too long (\(text.utf16.count.formatted())/2,000 characters). Send the full text as a snippet.").font(.caption).foregroundColor(NativeChatColors.warning)
                if let convertToSnippet { Button("Convert to snippet",action:convertToSnippet).buttonStyle(NativeToolbarButtonStyle()) }
            }
        }
    }
}

/// Read the responder at key-down so an input method or suggestion list keeps
/// Escape even while SwiftUI is publishing a change in composer focus.
private struct AttachmentPreparationEscape: NSViewRepresentable {
    let cancel: () -> Void
    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.cancel = cancel }

    final class KeyView: NSView {
        var cancel: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                  let window, window === event.window, window.attachedSheet == nil,
                  !(window.firstResponder is NativeComposerText.ComposerTextView),
                  (window.firstResponder as? NSTextView)?.isFieldEditor != true,
                  (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
            if !event.isARepeat { cancel?() }
            return true
        }
    }
}

struct NativeUploadStatusView: View {
    @ObservedObject var model: NativeChatPreviewModel
    var rootID: Int64? = nil
    var body: some View {
        if model.capturingScreenshot {
            HStack {ProgressView().controlSize(.small);Text("Select an area or window. Press Escape to cancel.").font(.caption);Spacer();Button("Cancel capture") {model.cancelScreenshotCapture()}.font(.caption)}
        } else if model.isPreparingAttachment(channelID: model.selection, rootID: rootID) {
            HStack {
                ProgressView().controlSize(.small)
                Text("Preparing attachments…").font(.caption)
                Spacer()
                Button("Cancel preparation") { model.cancelAttachmentPreparation() }
                    .font(.caption)
                    .background(AttachmentPreparationEscape(cancel: model.cancelAttachmentPreparation))
            }
        } else if model.uploading {
            HStack(spacing: 10) {
                ProgressView(value: model.uploadProgress?.fraction).progressViewStyle(.linear)
                    .frame(width: 80).accessibilityLabel("Attachment upload progress")
                Text(model.uploadProgress?.label ?? "Preparing attachment…")
                    .font(.caption).foregroundColor(NativeChatColors.muted).lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }
}

/// A native button stays keyboard- and accessibility-operable inside timeline and collection scroll views.
struct NativeMessageTextButton: NSViewRepresentable {
    let title: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    final class Button: NSButton {
        var activate: (() -> Void)?

        @objc func runAction() {
            guard isEnabled else { return }
            activate?()
        }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, let activate else { return false }
            activate()
            return true
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.setButtonType(.momentaryPushIn)
        button.isBordered = false
        button.font = .systemFont(ofSize: NSFont.systemFontSize)
        button.contentTintColor = NSColor(NativeChatColors.accent)
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.target = button
        button.action = #selector(Button.runAction)
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.title = NativeLocalizedStrings.text(title)
        button.setAccessibilityLabel(button.title)
        button.isEnabled = isEnabled
        button.activate = action
    }

    static func dismantleNSView(_ button: Button, coordinator: ()) {
        button.activate = nil
    }
}

/// Room at the right for the buttons shown while the pointer is over a message. A narrow column
/// keeps room only for the "more" button, and the others cover the end of the first line.
struct NativeMessageActionSpace: ViewModifier {
    static let narrowColumn: CGFloat = 480, narrowSpace: CGFloat = 40
    /// A row holds its column, the picture beside it and the margins.
    static let narrowRow = narrowColumn + 60
    let space: CGFloat

    func body(content: Content) -> some View { Lane(space: space) { content } }

    static func reserved(_ space: CGFloat, in width: CGFloat?) -> CGFloat {
        guard let width, width < narrowColumn else { return space }
        return min(space, narrowSpace)
    }
    private struct Lane: Layout {
        let space: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let content = subviews.first else { return .zero }
            let space = reserved(space, in: proposal.width)
            let size = content.sizeThatFits(.init(width: proposal.width.map { max(0, $0 - space) }, height: proposal.height))
            return CGSize(width: size.width + space, height: size.height)
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let space = reserved(space, in: proposal.width)
            subviews.first?.place(at: bounds.origin, proposal: .init(width: max(0, bounds.width - space), height: bounds.height))
        }
    }
}

struct NativeThreadView: View {
    @ObservedObject var appearancePreferences = NativeAppearancePreferences.shared
    @State private var showNASPicker = false
    @State private var showDrivePicker = false
    @State private var pendingNASSelection:ChatNASSelection?
    @ObservedObject var model: NativeChatPreviewModel
    @State private var windowActive = false
    @State private var atBottom = false
    @State private var initialScroll = true
    @State private var latestScrollRevision = UUID()
    @State private var requestedLatestReply: UUID?
    @State private var unseenReplies: Set<Int64> = []
    @State private var stickerPicker: NativeChatPreviewModel.StickerDestination?
    @State private var showMentions = false
    @State private var showSnippet = false
    @State private var snippetRecovery:NativeLongMessageSnippetRecovery?
    @State private var timelinePaging = NativeTimelinePaging()
    @State private var editorTarget = NativeComposerText.EditorTarget()
    @State private var composerSelection = NSRange(location: NSNotFound, length: 0)
    @State private var replyFocused = false
    @State private var editedHere = false
    @AppStorage("nativeDesktop.showsFormatting") private var showsFormatting = false
    /// Fills the panel beside the conversation, which already shows account notices and errors.
    var besideConversation = false
    /// The message box of the conversation has the keyboard, so Escape belongs to it.
    var conversationFocused = false
    /// False while another list presents the document it opened.
    var presentsDocuments = true
    var replyFocusChanged: (Bool) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Thread").nativeDialogTitle()
                Spacer()
                if model.loadingThread || model.preparingComposerAttachment { ProgressView().controlSize(.small) }
                if let root = model.threadRoot, let follows = model.followsThread(root) {
                    Button {
                        Task { await model.setThreadSubscription(root,enabled:!follows) }
                    } label: { Label(follows ? "Following" : "Follow",systemImage:follows ? "bell.badge.fill" : "bell") }
                        .buttonStyle(NativeToolbarButtonStyle()).disabled(!model.canAct(on:root))
                        .help(follows ? "Stop following this thread" : "Follow this thread in your collection")
                        .accessibilityLabel(follows ? "Unfollow thread" : "Follow thread")
                }
                Button { model.dismissThread() } label: { Image(systemName:"xmark") }
                    .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Close thread").help("Close thread")
                    .keyboardShortcut(preparingReplyAttachment || (besideConversation && (replyFocused || conversationFocused)) ? nil : .cancelAction)
                    .disabled(model.isEditingMessage)
            }.nativeDialogBar().frame(height: besideConversation ? 56 : nil)
            Rectangle().fill(NativeChatColors.separator).frame(height: 1)
            if let error = model.error, !besideConversation || (model.replies.isEmpty && !model.loadingThread && !model.threadIncomplete) {
                Text(error).foregroundColor(NativeChatColors.warning).font(.callout).padding(16)
            }
            if !besideConversation {
                NativeSessionNotices(model: model)
                NativeNotificationLookupStatus(model:model)
            }
            if model.latestThreadPageFailed {
                HStack {
                    Text("Could not load the latest replies.")
                    Button("Retry") { [reader = model.nativeThreadViewportToken] in
                        Task { await model.returnToLatestThreadReplies(reader: reader) }
                    }.disabled(model.loadingThread || model.isEditingMessage || preparingReplyAttachment)
                }.font(.callout).padding(.horizontal, 16).padding(.vertical, 8)
            }
            if model.threadIncomplete, !model.loadingThread, !model.loadingHistory, model.canInteract, model.threadContextIssue == nil {
                HStack {
                    Text("Some replies could not be loaded.")
                    Button("Retry") { Task { await model.refreshOpenThreadPreservingReader() } }.disabled(model.isEditingMessage)
                }.font(.callout).foregroundColor(NativeChatColors.muted).padding(.horizontal, 16).padding(.vertical, 8)
            }
            if let issue = model.threadContextIssue {
                HStack {
                    if issue == .lookupFailed {
                        Text("Could not load the selected reply.")
                        Button("Retry") { [reader = model.nativeThreadViewportToken] in
                            Task { await model.retryThreadContext(reader: reader) }
                        }.disabled(model.loadingThread || model.isEditingMessage)
                    } else {
                        Text("Message no longer available")
                    }
                }.font(.callout).foregroundColor(NativeChatColors.muted).padding(.horizontal, 16).padding(.vertical, 8)
            }
            threadTimeline.background(NativeConversationWallpaper(model: model, settings: appearancePreferences.followsAccount ? model.appearanceSettings : nil, behindMessages: true)).nativeConversationScrollDrop(model:model)
                .overlay(alignment: .top) { NativeParkedMessageEditNotice(model: model, inThread: true) }
                .overlay(alignment: .bottom) {
                    if !unseenReplies.isEmpty {
                        Button {
                            if model.threadViewingContext {
                                Task { [reader = model.nativeThreadViewportToken] in
                                    await model.returnToLatestThreadReplies(reader: reader)
                                }
                            } else {
                                requestedLatestReply = UUID()
                            }
                        } label: {
                            Label("New replies", systemImage: "arrow.down")
                        }
                        .buttonStyle(NativeSendButtonStyle())
                        .help("Jump to the latest reply")
                        .disabled(model.loadingThread || model.isEditingMessage || preparingReplyAttachment)
                        .padding(.bottom, 8)
                    }
                }
            NativeSlashReplies(model: model, rootID: model.threadRoot?.id)
            NativeSendingMessages(model: model, rootID: model.threadRoot?.id)
            if let root = model.threadRoot { NativeUploadQueueView(model: model, channelID: root.channel_id, rootID: root.id) }
            if let readOnly = model.selectedChannel.flatMap(model.readOnlyConversation) {
                NativeReadOnlyNotice(conversation: readOnly, draft: model.replyDraft, names: model.mentionNames).padding(16)
            } else {
            VStack(alignment: .leading, spacing: 0) {
                if showsFormatting {
                    NativeFormattingToolbar(text: model.replyDraft, selection: composerSelection, editorTarget: editorTarget, focused: $replyFocused)
                        .disabled(model.isEditingMessage || model.sending).padding(.horizontal, 7).padding(.top, 6)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    replyAddMenu
                    ZStack(alignment: .topLeading) {
                        if model.replyDraft.isEmpty {
                            Text("Reply in thread").font(.system(size: NativeChatMetrics.reading)).lineLimit(1).foregroundColor(NativeChatColors.muted)
                                .padding(.leading, 9).padding(.top, 5).allowsHitTesting(false).accessibilityHidden(true)
                        }
                        NativeAutocompleteComposer(model: model, channelID: model.threadRoot?.channel_id ?? -1, rootID: model.threadRoot?.id, text: Binding(get: { model.replyDraft }, set: { model.replyDraft = $0 }), selection: $composerSelection, focused: $replyFocused, label: "Reply to thread", minimumHeight: NativeAutocompleteComposer.messageMinimum, maximumHeight:automaticallySizesReplyComposer && model.isEditingMessage ? NativeAutocompleteComposer.messageMinimum : automaticallySizesReplyComposer ? NativeAutocompleteComposer.maximumHeight(inWindowOf:threadViewSize.height,minimum:NativeAutocompleteComposer.messageMinimum) : 100,automaticallySizes:automaticallySizesReplyComposer,onSubmit:{ model.submitMessage(inThread:true) },editorTarget:editorTarget,paging:timelinePaging, onAttachmentInput:{ model.receiveComposerAttachment($0,inThread:true) })
                            .id(model.threadRoot?.id).disabled(model.isEditingMessage)
                            .font(.system(size: NativeChatMetrics.reading)).scrollContentBackground(.hidden)
                            .padding(.top, 1)
                            .accessibilityLabel("Reply to thread")
                    }
                    Button { showsFormatting.toggle() } label: { Image(systemName: "textformat") }
                        .buttonStyle(NativeToolbarButtonStyle(selected: showsFormatting))
                        .accessibilityLabel("Formatting").accessibilityAddTraits(showsFormatting ? .isSelected : [])
                        .help(showsFormatting ? "Hide formatting" : "Show formatting")
                    Button { stickerPicker = model.stickerDestination(inThread: true) } label: { Image(systemName: "face.smiling") }
                        .accessibilityLabel("Emoji and stickers for thread").disabled(!model.canComposeInThread)
                        .popover(item: $stickerPicker) { destination in
                            NativeComposerEmojiPicker(preferences: model.emojiPreferences, chooseEmoji: { kind in
                                guard stickerPicker == destination, model.stickerDestination(inThread: true) == destination,
                                      editorTarget.insert(kind, into: model.replyDraft) else { return }
                                model.emojiPreferences.record(kind)
                            }, chooseSticker: { name in
                                guard stickerPicker == destination else { return }
                                stickerPicker = nil
                                Task { await model.sendSticker(name, to: destination) }
                            }, assets: model.stickers)
                        }
                        .onChange(of: stickerPicker) { if model.canComposeInThread, !model.isEditingMessage { editorTarget.followPicker(open: $0 != nil, $replyFocused) } }
                    Button { showMentions = true } label: { Image(systemName: "at") }
                        .accessibilityLabel("Mention someone in thread").disabled(!model.canComposeInThread)
                        .popover(isPresented: $showMentions) {
                            if let channelID = model.threadRoot?.channel_id {
                                NativeMentionPicker(model: model, channelID: channelID, rootID: model.threadRoot?.id, restoreFocus: { replyFocused = true }) { mention in
                                    let edit = ChatComposerEdit.insert(mention, into: model.replyDraft, selection: composerSelection, separated: true)
                                    model.replyDraft = edit.text; composerSelection = edit.selection
                                    showMentions = false; replyFocused = true
                                }
                            }
                        }
                    Button { guard NativeComposerText.allowsComposerAction else { return };model.submitMessage(inThread:true) } label: { Image(systemName: "arrow.up") }
                        .accessibilityLabel(model.sending && !model.canReply ? "Sending…" : "Reply").help("Reply")
                        .keyboardShortcut(besideConversation ? nil : KeyboardShortcut(.return, modifiers: .command)).buttonStyle(NativeComposerSendStyle())
                        .disabled(!model.canReply).padding(.leading, 4)
                }.buttonStyle(NativeToolbarButtonStyle()).padding(7)
                NativeUploadStatusView(model: model, rootID: model.threadRoot?.id).padding(.horizontal, 12)
                NativeMessageLengthNotice(text: model.replyDraft,convertToSnippet:model.prepareLongMessageSnippet(inThread:true) == nil ? nil : { snippetRecovery = model.prepareLongMessageSnippet(inThread:true) }).padding(.horizontal, 12)
                if model.replyNeedsDeliveryCheck {
                    Text("Draft kept · Check the thread").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                        .padding(.horizontal, 12).padding(.bottom, 8)
                }
            }.background(NativeChatColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: NativeChatMetrics.cardRadius).stroke(replyFocused ? NativeChatColors.muted.opacity(0.6) : NativeChatColors.separator, lineWidth: 1))
                .padding(.horizontal, besideConversation ? 12 : 20).padding(.top, 8).padding(.bottom, 24)
                .overlay(alignment: .bottom) {
                    HStack(spacing: 8) {
                        NativeTypingIndicator(presence: model.typing, channelID: model.threadRoot?.channel_id, threadID: model.threadRoot?.id ?? 0, ownerID: model.userID, names: model.names)
                        Spacer(minLength: 0)
                        if replyFocused, !model.replyDraft.isEmpty {
                            NativeReturnKeyHint(action: .reply).font(.system(size: 11)).foregroundColor(NativeChatColors.muted)
                        }
                    }.frame(height: 24).padding(.horizontal, 32)
                }
            }
        }.frame(width:besideConversation ? nil : threadViewSize.width,height:besideConversation ? nil : threadViewSize.height)
            .frame(maxWidth:besideConversation ? .infinity : nil,maxHeight:besideConversation ? .infinity : nil).background(NativeChatColors.canvas)
            .onAppear { focusOpenedThread() }
            .onChange(of: replyFocused) { replyFocusChanged($0); if !$0 { model.composerLostFocus() } }
            .onChange(of: model.replyDraft) { _ in model.replyEdited(focused: replyFocused) }
            .onReceive(model.threadFocusRequests) { focusOpenedThread() }
            .foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .background(NativeWindowActivity { active in
                windowActive = active; updateReadVisibility()
            })
            .onReceive(model.threadReplyArrivals) { id in
                if !atBottom || model.threadViewingContext { unseenReplies.insert(id) }
            }
            .onReceive(model.ownReplyArrivals) { root in
                if root == model.threadRoot?.id { requestedLatestReply = UUID() }
            }
            .onReceive(model.collectionChanges) { change in
                if case .deleted = change.state, change.accountGeneration == model.accountGeneration,
                   change.channelID == model.threadRoot?.channel_id { unseenReplies.remove(change.postID) }
            }
            .onChange(of: atBottom) { bottom in
                if bottom && !model.threadViewingContext { unseenReplies.removeAll() }
            }
            // Everything was already on screen when the last replies loaded, so `atBottom` does not change.
            .onChange(of: model.threadViewingContext) { context in
                if !context && atBottom { unseenReplies.removeAll() }
            }
            .onChange(of: model.nativeThreadViewportToken) { _ in unseenReplies.removeAll() }
            .onChange(of: model.loadingThread) { loading in
                if loading && model.replies.isEmpty { initialScroll = true }
                updateReadVisibility()
            }
            .onChange(of: model.liveStatus) { _ in updateReadVisibility() }
            .onChange(of: model.imageViewerPost?.id) { _ in updateReadVisibility() }
            .onChange(of:model.documentPreviewPost?.id) { _ in updateReadVisibility() }
        .onChange(of:model.documentPreviewIsPresented) { _ in updateReadVisibility() }
            .onChange(of:model.attachmentBatch?.id) { _ in updateReadVisibility() }
            .onChange(of:model.preparingComposerAttachment) { _ in updateReadVisibility() }
            .onChange(of: model.isEditingMessage) { editing in
                // The conversation beside the thread takes the keyboard back after its own edits.
                if editing { editedHere = !besideConversation || model.isEditingInThread }
                replyFocused = !editing && editedHere
                if editing { showMentions = false; stickerPicker = nil }
            }
            .onChange(of: model.connected) { connected in if !connected { showMentions = false; stickerPicker = nil } }
            .onChange(of: model.threadRoot?.id) { _ in
                showMentions = false; stickerPicker = nil
                composerSelection = NSRange(location: NSNotFound, length: 0)
                atBottom = false; initialScroll = true
                model.updateThreadReadingVisibility(active:false,atBottom:false)
                focusOpenedThread()
            }
            .slashCommandSheet(model: model, inThread: true) {
                replyFocused = model.threadRoot != nil && model.canComposeInThread && !model.isEditingMessage
            }
            .modifier(NativePastedSnippetSheet(model: model, inThread: true))
            .sheet(isPresented:$showSnippet) { if let root = model.threadRoot { NativeSnippetComposer(model:model,channelID:root.channel_id,rootID:root.id) } }
            .sheet(item:$snippetRecovery) { recovery in NativeSnippetComposer(model:model,channelID:recovery.channelID,rootID:recovery.rootID,recovery:recovery) }
            .sheet(isPresented:Binding(get:{ model.pollAttachmentOwner == nil && model.searchDocumentOwner == nil && model.collectionDocumentOwner == nil && model.documentPreviewIsPresented && presentsDocuments },set:{ if !$0 && model.pollAttachmentOwner == nil && model.searchDocumentOwner == nil && model.collectionDocumentOwner == nil && model.documentPreviewIsPresented { model.closeDocumentPreview() } })) {
            NativeDocumentPreview(model:model)
        }
        .sheet(isPresented:$showDrivePicker) {NativeDriveFilePicker(model:model,inThread:true)}
        .sheet(isPresented:$showNASPicker,onDismiss:{if let pendingNASSelection {model.stageNASFiles(pendingNASSelection)};pendingNASSelection = nil}) {NativeNASFilePicker(model:model,inThread:true) {pendingNASSelection = $0}}
        .sheet(isPresented:Binding(get:{ model.presentsAttachmentReview(inThread:true) },set:{ if !$0 { model.dismissAttachmentBatch() } })) {
            if let batch = model.attachmentBatch { NativeAttachmentBatchView(model:model,batch:batch) }
        }
        .sheet(isPresented: Binding(get: { model.pollAttachmentOwner == nil && model.searchImageOwner == nil && model.imageViewerPost != nil }, set: { if !$0,model.pollAttachmentOwner == nil,model.searchImageOwner == nil { model.closeImageViewer() } })) {
                NativeImageViewer(model: model)
            }
            .onDisappear { model.updateThreadReadingVisibility(active: false, atBottom: false) }
            .nativeConversationFileDrop(model:model,inThread:true)
            .interactiveDismissDisabled(preparingReplyAttachment)
    }
    /// A new window took the keyboard by itself. A panel has to ask for it.
    /// The reply box takes text while another message is being sent, so that is no reason to leave the keyboard elsewhere.
    private func focusOpenedThread() {
        guard besideConversation, !model.isEditingMessage, model.selectedConversationIsWritable else { return }
        replyFocused = true
    }
    private var replyAddMenu: some View {
        Menu {
            Group {
                Button("From this Mac…") {Task {await model.chooseAttachment(inThread:true)}}.disabled(model.preparingComposerAttachment)
                Button("Capture screenshot…") {model.captureScreenshot(inThread:true)}.disabled(model.preparingComposerAttachment || model.attachmentBatch != nil)
                Button("Capture without this window…") {model.captureScreenshot(inThread:true,capture:NativeScreenshotCapture.captureHidingApp)}.disabled(model.preparingComposerAttachment || model.attachmentBatch != nil)
                Button("From NAS…") {showNASPicker = true}.disabled(!model.canChooseNASFiles(inThread:true))
                Button("From Synology Drive…") {showDrivePicker = true}.disabled(!model.canChooseDriveFiles(inThread:true))
            }.disabled(!model.canComposeInThread || !ChatMessageText.isAllowed(model.replyDraft))
            Divider()
            Button("Create a snippet") { snippetRecovery = nil;showSnippet = true }.disabled(!model.canCreateSnippet(inThread:true))
        } label: { Image(systemName: "plus").font(.system(size: 14, weight: .medium)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(NativeChatColors.muted)
            .frame(width: 30, height: 30)
            .accessibilityLabel("Add to reply").help("Add a file or snippet")
    }
    private var preparingReplyAttachment: Bool {
        model.isPreparingAttachment(channelID: model.selection, rootID: model.threadRoot?.id)
    }
    var usesNativeVirtualTimeline = NativeChatAppConfiguration.usesNativeMessageViewport
    func usingNativeMessageViewport()->Self { var value = self;value.usesNativeVirtualTimeline = true;return value }
#if DEBUG
    var fixtureThreadEditors:[Int64:NativeMessageEditorFixture] = [:]
    var nativeVirtualFixtureSize:NSSize?
    var nativeVirtualAutomaticComposer = true
    func usingNativeVirtualTimeline(fixtureEditors:[Int64:NativeMessageEditorFixture] = [:],fixtureSize:NSSize? = nil,automaticallySizesComposer:Bool = false)->Self {
        var value = self;value.usesNativeVirtualTimeline = true;value.fixtureThreadEditors = fixtureEditors;value.nativeVirtualFixtureSize = fixtureSize;value.nativeVirtualAutomaticComposer = automaticallySizesComposer;return value
    }
#endif
    private var automaticallySizesReplyComposer:Bool {
#if DEBUG
        return nativeVirtualAutomaticComposer
#else
        return true
#endif
    }
    private var threadViewSize:NSSize {
#if DEBUG
        if usesNativeVirtualTimeline,let size = nativeVirtualFixtureSize,size.width.isFinite,size.height.isFinite,size.width > 0,size.height > 0 { return size }
#endif
        return NSSize(width:640,height:680)
    }
    @ViewBuilder private var threadTimeline:some View {
        if usesNativeVirtualTimeline {
#if DEBUG
            NativeVirtualTimeline(model:model,onBottomChanged:{ bottom in
                atBottom = bottom;updateReadVisibility()
            },paging:timelinePaging,fixtureEditors:fixtureThreadEditors,inThread:true,threadLatestRequest:requestedLatestReply,traceViewportGeometry:nativeVirtualFixtureSize != nil && nativeVirtualAutomaticComposer)
#else
            NativeVirtualTimeline(model:model,onBottomChanged:{ bottom in
                atBottom = bottom;updateReadVisibility()
            },paging:timelinePaging,inThread:true,threadLatestRequest:requestedLatestReply)
#endif
        } else { standardThreadTimeline }
    }
    private func threadPageNavigation(_ proxy: ScrollViewProxy) -> NativeTimelineViewport.Navigation {
        let account = model.accountGeneration, channel = model.selection
        let root = model.threadRoot?.id, token = model.nativeThreadViewportToken
        // The thread already follows resize and latest requests through NativeScrollVisibility.
        // This navigation restores the visible reply after older rows are inserted.
        return .init(revision: latestScrollRevision, target: nil, alignment: .center, isCurrent: {
            model.accountGeneration == account && model.selection == channel && root != nil &&
                model.threadRoot?.id == root && model.nativeThreadViewportToken == token && !model.loadingThread
        }, lastPostID: model.replies.last?.id, firstPostID: model.replies.first?.id,
           contains: { id in model.replies.contains { $0.id == id } }, postCount: model.replies.count,
           maintainsAnchorDuringReflow: false, jump: { id, alignment in
               if case .latest = alignment { proxy.scrollTo("thread-bottom", anchor: .bottom) }
               else { proxy.scrollTo(id, anchor: .center) }
           })
    }

    private var standardThreadTimeline:some View {
        let visibleReplies = model.timelinePosts(inThread: true)
        return ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let root = model.threadRoot {
                            NativeMessageRow(post: root, model: model, showsReplyAction: false)
                            NativeThreadReplyDivider(count: model.openThreadReplyCount)
                        }
                        if model.threadViewingContext {
                            NativeMessageTextButton(title: "Back to latest replies") { [reader = model.nativeThreadViewportToken] in
                                Task { await model.returnToLatestThreadReplies(reader: reader) }
                            }
                                .fixedSize().disabled(model.loadingThread || model.isEditingMessage)
                        }
                        if model.canLoadOlderReplies {
                            NativeMessageTextButton(title: model.loadingThread ? "Loading…" : "Load earlier replies") {
                                Task { await model.loadOlderReplies() }
                            }.fixedSize().disabled(model.loadingThread)
                        }
                        if model.showsEmptyThread {
                            Text("No replies yet.").foregroundColor(NativeChatColors.muted)
                        }
                        // Measure the root and paging controls at their actual heights.
                        // Only reply rows participate in the lazy stack's height estimates.
                        if !visibleReplies.isEmpty {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(visibleReplies.enumerated()), id: \.element.id) { item in
                                    let reply = item.element
                                    let previous = item.offset > 0 ? visibleReplies[item.offset - 1] : nil
                                    let continuation = model.selectedChannel?.encrypted == false && NativeTimelineGrouping.isContinuation(reply, after: previous, calendar: .current)
                                    VStack(alignment: .leading, spacing: 0) {
                                        if let priorDate = previous?.date ?? model.threadRoot?.date, !Calendar.current.isDate(priorDate, inSameDayAs: reply.date) {
                                            NativeTimelineDayHeading(date: reply.date, model: model)
                                        }
                                        NativeMessageRow(post: reply, model: model, showsReplyAction: false, isContinuation: continuation)
                                            .padding(.top, previous == nil || continuation ? 0 : 14)
                                            .id(reply.id)
                                            .background(NativeTimelineRowMarker(postID:reply.id,token:model.nativeThreadViewportToken).allowsHitTesting(false))
                                    }
                                }
                            }
                        }
                        if model.threadViewingContext,model.canLoadNewerReplies {
                            NativeMessageTextButton(title: model.loadingThread ? "Loading…" : "Load newer replies") { Task { await model.loadNewerReplies() } }
                                .fixedSize().disabled(model.loadingThread)
                        }
                    }
                        .padding(.bottom, 9)
                        .padding(.horizontal,16).padding(.vertical,20).frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .bottom) {
                            Color.clear.frame(height: 1).id("thread-bottom").allowsHitTesting(false)
                        }
                        .background(NativeTimelineViewport(token:model.nativeThreadViewportToken,paging:timelinePaging,model:model,inThread:true,navigation:initialScroll || atBottom ? nil : threadPageNavigation(proxy),changed:{ [token = model.nativeThreadViewportToken,account = model.accountGeneration,channel = model.threadRoot?.channel_id,root = model.threadRoot?.id] postID,bottom in
                            guard let channel,let root else { return }
                            model.noteThreadViewport(postID:postID,atBottom:bottom,token:token,account:account,channelID:channel,rootID:root)
                        }).allowsHitTesting(false))
                        .background(NativeScrollVisibility(readerContext: .init(account:model.accountGeneration,channelID:model.threadRoot?.channel_id,threadID:model.threadRoot?.id,viewportToken:model.nativeThreadViewportToken,isLoading:model.loadingThread,latestRevision:latestScrollRevision),keepLatestAfterResize: { [account = model.accountGeneration,selection = model.selection,channel = model.threadRoot?.channel_id,root = model.threadRoot?.id,token = model.nativeThreadViewportToken] isCurrent in
                            DispatchQueue.main.async {
                                guard isCurrent(),root != nil,model.accountGeneration == account,model.selection == selection,
                                      model.threadRoot?.channel_id == channel,model.threadRoot?.id == root,
                                      model.nativeThreadViewportToken == token,!model.loadingThread,!model.threadViewingContext else { return }
                                proxy.scrollTo("thread-bottom",anchor:.bottom)
                                initialScroll = false
                            }
                        }) { bottom in atBottom = bottom; updateReadVisibility() })
                }
                    .onAppear { scrollInitialThreadIfNeeded(proxy) }
                    .onChange(of: requestedLatestReply) { _ in scrollToLatestReply(proxy) }
                    .onChange(of: model.nativeThreadViewportToken) { _ in
                        initialScroll = true
                        scrollInitialThreadIfNeeded(proxy)
                    }
                    .onChange(of: model.editRequest(inThread: true)) { request in
                        if let request { proxy.scrollTo(request.postID, anchor: .center) }
                    }
                    .onChange(of: model.parkedEditScroll(inThread: true)) { request in
                        if request != nil, let id = model.parkedMessageEdit?.postID { proxy.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of:model.nativeThreadScrollPostID) { target in
                        guard target != nil else { return }
                        initialScroll = true
                        scrollInitialThreadIfNeeded(proxy)
                    }
                    .onChange(of:model.loadingThread) { loading in if !loading { scrollInitialThreadIfNeeded(proxy) } }
                    .onReceive(model.$replies) { incoming in
                        // Published delivers the new list before the rows grow. At
                        // that point atBottom still describes the reader's position.
                        if let last = incoming.last, last.id != model.replies.last?.id, atBottom,
                           last.thread_id == model.threadRoot?.id, !model.threadViewingContext, !model.loadingThread {
                            latestScrollRevision = UUID()
                        }
                    }
                    .onChange(of: model.replies.last?.id) { _ in
                        scrollInitialThreadIfNeeded(proxy)
                        updateReadVisibility()
                    }
            }
    }
    private func scrollToLatestReply(_ proxy: ScrollViewProxy) {
        proxy.scrollTo("thread-bottom", anchor: .bottom)
        // The last reply may acquire its measured height after the view-ID jump.
        latestScrollRevision = UUID()
    }

    private func scrollInitialThreadIfNeeded(_ proxy:ScrollViewProxy) {
        guard initialScroll,!model.loadingThread,!model.replies.isEmpty,let root = model.threadRoot else { return }
        let account = model.accountGeneration,token = model.nativeThreadViewportToken
        DispatchQueue.main.async {
            guard initialScroll,!model.loadingThread,!model.replies.isEmpty,model.accountGeneration == account,
                  model.nativeThreadViewportToken == token,model.selection == root.channel_id,
                  model.threadRoot?.id == root.id else { return }
            if let target = model.nativeThreadScrollPostID, model.replies.contains(where: { $0.id == target }) {
                proxy.scrollTo(target, anchor: .center)
            } else if !model.threadViewingContext {
                scrollToLatestReply(proxy)
            }
            initialScroll = false
        }
    }
    private func updateReadVisibility() { model.updateThreadReadingVisibility(active: windowActive, atBottom: atBottom) }
}

/// Recycled rows use the original navigation time, including when they appear mid-fade.
private struct NativeMessageJumpHighlight: View {
    let start: Date
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sampledAt = Date()

    var body: some View {
        let end = start.addingTimeInterval(3)
        let remaining = end.timeIntervalSince(sampledAt)
        let strength = reduceMotion ? (remaining > 0 ? 1.0 : 0.0) : min(1, max(0, remaining / 0.75))
        Color(red: 115 / 255, green: 184 / 255, blue: 248 / 255)
            .opacity(0.15 * strength)
            .task(id: start) {
                let fadeStarts = end.addingTimeInterval(-0.75)
                while !Task.isCancelled {
                    let now = Date()
                    sampledAt = now
                    guard now < end else { return }
                    let next = reduceMotion ? end : max(fadeStarts, min(end, now.addingTimeInterval(1.0 / 30)))
                    try? await Task.sleep(for: .seconds(next.timeIntervalSince(now)))
                }
            }
    }
}

struct NativeMessagePhoto: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    let openLabel: String
    var canOpen = true
    let open: () -> Void
    private enum Action { case open, save }
    @FocusState private var focus: Action?
    @State private var hovered = false

    var body: some View {
        Button(action: open) { NativeImageThumbnail(post: post, model: model) }
            .buttonStyle(.plain)
            .disabled(!canOpen)
            .focusable(canOpen)
            .focused($focus, equals: .open)
            .keyboardShortcut(focus == .open ? KeyboardShortcut(.space, modifiers: []) : nil)
            .accessibilityLabel(openLabel)
            .overlay { NativeFileDragSource(post: post, model: model, help: canOpen ? NativeLocalizedStrings.text("Open image") : nil, open: canOpen ? open : nil) }
            .overlay(alignment: .bottomTrailing) {
                if model.imageCopy?.postID == post.id {
                    ProgressView().controlSize(.small).padding(6).background(.regularMaterial, in: Circle()).padding(8)
                        .allowsHitTesting(false).accessibilityLabel("Copying image…")
                }
            }
            .overlay(alignment: .topTrailing) {
                if model.canSaveAttachment(post) {
                    // The button stays while it saves, so that a second click does not open the picture under it.
                    let saving = model.downloading.contains(post.id), shown = saving || hovered || focus != nil
                    ZStack(alignment: .topTrailing) {
                        LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 40)
                            .opacity(shown ? 1 : 0)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        Button {
                            if saving { NativeCancelSaveClick.perform { model.cancelDownload(postID: post.id) } }
                            else { Task { await model.saveAttachment(post) } }
                        } label: {
                            Image(systemName: saving ? "xmark" : "arrow.down.to.line")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.white)
                                .opacity(shown ? 1 : 0)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable()
                        .focused($focus, equals: .save)
                        .keyboardShortcut(focus == .save ? KeyboardShortcut(.space, modifiers: []) : nil)
                        .accessibilityLabel((saving ? "Cancel download of " : "Save ") + model.attachmentName(post))
                        .help(saving ? "Cancel download" : "Save attachment")
                        .background {
#if DEBUG
                            NativeMessageActionMarker(postID: post.id, kind: "file-save")
#endif
                        }
                        .disabled(!saving && !model.canStartSavingAttachment(post))
                        .padding(2)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .background { PhotoHoverTracking(hovered: $hovered) }
    }
}

/// In the message list, the list itself opens the menu of a message.
private struct NativeStandaloneMessageMenu<Items: View>: ViewModifier {
    let enabled: Bool
    @ViewBuilder let items: () -> Items
    func body(content: Content) -> some View {
        if enabled { content.contextMenu { items() } } else { content }
    }
}

/// Shows a message's buttons while the pointer is over it. SwiftUI's own hover keeps a message marked
/// after it moved away from a still pointer, for example while a conversation loads.
struct NativeMessageHoverTracking: NSViewRepresentable {
    @Binding var hovered: Bool

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.setAccessibilityElement(false)
        return view
    }
    func updateNSView(_ view: TrackingView, context: Context) {
        view.onHover = { if hovered != $0 { hovered = $0 } }
    }
    static func dismantleNSView(_ view: TrackingView, coordinator: ()) { view.onHover = nil; view.leave() }

    final class TrackingView: NSView {
        /// There is one pointer, so at most one message is under it.
        private(set) static weak var current: TrackingView?
        var onHover: ((Bool) -> Void)?
        /// Where the pointer is in the window.
        var pointer: (NSWindow) -> NSPoint = { $0.mouseLocationOutsideOfEventStream }
        private var area: NSTrackingArea?
        private var resigned: NSObjectProtocol?

        override init(frame: NSRect) {
            super.init(frame: frame)
            // Otherwise the area reaches into the next message and takes the pointer from it.
            clipsToBounds = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if area == nil {
                let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
                addTrackingArea(area); self.area = area
            }
            // AppKit asks for this after the message moved, and says nothing about the pointer.
            leaveIfPointerIsElsewhere()
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { leave() } }
        override func mouseEntered(with event: NSEvent) { enter() }
        override func mouseExited(with event: NSEvent) { leave() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func enter() {
            if Self.current !== self { Self.current?.leave() }
            Self.current = self
            if resigned == nil {
                resigned = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.leave() }
                }
            }
            onHover?(true)
        }
        func leave() {
            guard Self.current === self else { return }
            Self.current = nil
            resigned.map(NotificationCenter.default.removeObserver); resigned = nil
            onHover?(false)
        }
        private var isUnderPointer: Bool {
            // The visible area alone can reach past the message.
            window.map { visibleRect.intersection(bounds).contains(convert(pointer($0), from: nil)) } ?? false
        }
        private func leaveIfPointerIsElsewhere() {
            guard Self.current === self, !isUnderPointer else { return }
            // The message may be moving inside a SwiftUI update, which must not change its state.
            DispatchQueue.main.async { [weak self] in
                guard let self, !isUnderPointer else { return }
                leave()
            }
        }
    }
}

/// Keep the photo controls available when the pointer enters an inactive reader window.
private struct PhotoHoverTracking: NSViewRepresentable {
    @Binding var hovered: Bool

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.clipsToBounds = true
        view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                            owner: view, userInfo: nil))
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onHover = { hovered = $0 }
    }

    final class TrackingView: NSView {
        var onHover: ((Bool) -> Void)?
        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct NativeImageThumbnail: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    var body: some View {
        NativePostThumbnail(post: post, model: model) { image in
            MessageThumbnailLayout(metadata: post.file_props?.image, decodedSize: image?.size) {
                if let image {
                    NativeInlineImageView(image: image, label: "Image attachment: " + model.attachmentName(post))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else if post.file_props?.image != nil {
                    Image(systemName: "photo").foregroundColor(NativeChatColors.muted)
                } else {
                    Label("Image attachment", systemImage: "photo").font(.callout).foregroundColor(NativeChatColors.muted)
                }
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .help("Open image")
    }
}

/// Reserve the server's message-image size while the medium thumbnail loads.
/// Small photos keep their original size inside a larger click target.
struct MessageThumbnailLayout: Layout {
    let metadata: ChatPreviewImageDimensions?
    let decodedSize: CGSize?

    private func imageArea(width: CGFloat?) -> CGSize {
        let fallback = CGSize(width: 320, height: 240)
        let source = metadata.map { CGSize(width: $0.width, height: $0.height) } ?? fallback
        let maximum = metadata == nil ? fallback : CGSize(width: 400, height: 300)
        let availableWidth = min(maximum.width, width ?? maximum.width)
        guard availableWidth > 0 else { return .zero }
        let scale = min(1, availableWidth / source.width, maximum.height / source.height)
        return CGSize(width: min(availableWidth, max(1, (source.width * scale).rounded())),
                      height: max(1, (source.height * scale).rounded()))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let area = imageArea(width: proposal.width)
        guard metadata != nil, area.width > 0 else { return area }
        return CGSize(width: max(area.width, min(70, proposal.width ?? 70)), height: max(70, area.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let area = imageArea(width: bounds.width)
        var size = area
        if metadata == nil, let decodedSize {
            size = CGSize(width: min(area.width, decodedSize.width), height: min(area.height, decodedSize.height))
        }
        let center = metadata != nil
        view.place(at: CGPoint(x: center ? bounds.midX : bounds.minX, y: bounds.midY),
                   anchor: center ? .center : .leading, proposal: ProposedViewSize(size))
    }
}

struct NativeMessageFileContent: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    var openReferencedImage: (() -> Void)?

    @ViewBuilder var body: some View {
        if post.file_props?.is_image == true, model.canReadImageSource(post) {
            NativeMessagePhoto(post: post, model: model, openLabel: "Open image: " + model.attachmentName(post),
                               canOpen: openReferencedImage != nil || model.canOpenTimelineImage(post)) {
                if let openReferencedImage { openReferencedImage() } else { model.openImage(post) }
            }
                .background {
#if DEBUG
                    NativeMessageActionMarker(postID:post.id,kind:"image-open")
#endif
                }
        } else if model.canReadSnippet(post) {
            NativeSnippetCard(post: post, model: model)
        } else {
            NativeFileAttachmentCard(post: post, model: model)
        }
    }
}
