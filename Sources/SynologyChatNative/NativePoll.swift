import SwiftUI

@MainActor final class NativePollStore:ObservableObject {
    @Published private(set) var details:ChatPollDetails?
    @Published private(set) var busy = false
    /// A change is on its way to the server. A refresh does not count.
    @Published private(set) var submitting = false
    @Published private(set) var problem: ChatPollError?
    var failure: String? { problem?.message }
    private(set) var task:Task<Void,Never>?
    private var revision = UUID()
    private var pendingRefresh = false
    static let voteChanged = ChatPollError(NativeLocalizedStrings.text("Your vote changed on another device. Check your choice and vote again."))
    func refresh(model:NativeChatPreviewModel,post:ChatPost) {
        if busy { pendingRefresh = true;return }
        run(model:model,post:post,action:nil)
    }
    func update(model:NativeChatPreviewModel,post:ChatPost,action:ChatPollAction) { guard !busy else { return };run(model:model,post:post,action:action) }
    private func run(model:NativeChatPreviewModel,post:ChatPost,action:ChatPollAction?) {
        let id = UUID();revision = id;busy = true;submitting = action != nil;problem = nil
        // A vote replaces the whole selection, so it counts only for the selection that was on screen.
        let shown = model.userID.flatMap { me in details?.poll.selected(by:me) }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let result:ChatPollDetails
                if let action { result = try await model.updatePoll(post,action:action,replacing:shown) }
                else { result = try await model.pollDetails(post) }
                guard !Task.isCancelled, self.revision == id else { return }
                guard model.canReadPoll(post) else { throw ChatPollError.unavailable }
                self.details = result
            } catch {
                guard !Task.isCancelled,self.revision == id else { return }
                if case ChatPollError.unavailable = error { self.details = nil }
                if error as? ChatPollError == Self.voteChanged,let fresh = try? await model.pollDetails(post) {
                    guard !Task.isCancelled,self.revision == id else { return }
                    self.details = fresh
                }
                self.problem = (error as? ChatPollError) ?? ChatPollError(NativeChatPreviewModel.refusalMessage(error) ?? NativeLocalizedStrings.text(action == nil
                    ? "Could not load this poll. Refresh to try again." : "Could not confirm this poll change. Refresh before trying again."))
            }
            guard self.revision == id else { return };self.busy = false;self.submitting = false;self.task = nil
            if self.pendingRefresh { self.pendingRefresh = false;self.refresh(model:model,post:post) }
        }
    }
    func clear() { revision = UUID();task?.cancel();task = nil;details = nil;problem = nil;busy = false;submitting = false;pendingRefresh = false }
}

struct NativePollResultRow: View {
    let result: ChatPollResult
    var selected: Bool? = nil
    var multiple = false
    var lineLimit: Int? = nil

    /// Square marks mean that several options can be chosen, round ones that only one can.
    static func mark(selected: Bool, multiple: Bool) -> String {
        multiple ? (selected ? "checkmark.square.fill" : "square") : (selected ? "checkmark.circle.fill" : "circle")
    }

    var body: some View {
        HStack(spacing: 10) {
            if let rank = result.rank {
                Text(verbatim: "#\(rank)")
                    .font(.nativeHeading).monospacedDigit()
                    .foregroundColor(rank <= 3 ? NativeChatColors.accent : NativeChatColors.muted)
                    .accessibilityLabel(NativeLocalizedStrings.integer("Rank %lld", Int64(rank)))
            } else if let selected {
                Image(systemName: Self.mark(selected: selected, multiple: multiple))
                    .foregroundColor(selected ? NativeChatColors.accent : NativeChatColors.muted)
                    .accessibilityHidden(true)
            }
            Text(result.choice.text).multilineTextAlignment(.leading).lineLimit(lineLimit).help(result.choice.text)
            Spacer(minLength: 8)
            Text("\(result.choice.count)").monospacedDigit().foregroundColor(NativeChatColors.muted)
                .accessibilityLabel(NativeLocalizedStrings.count("%lld votes", Int64(result.choice.count)))
        }
        .accessibilityElement(children: .combine)
    }
}

/// Compares one option with the option that has the most votes.
struct NativePollBar: View {
    let count: Int
    let maximum: Int
    static func maximum(of poll: ChatPoll) -> Int { max(1, poll.choices.map(\.count).max() ?? 0) }
    static func share(_ count: Int, of maximum: Int) -> Double { min(1, max(0, Double(count) / Double(max(1, maximum)))) }
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(NativeChatColors.elevated)
                RoundedRectangle(cornerRadius: 2).fill(NativeChatColors.accent.opacity(0.65))
                    .frame(width: geometry.size.width * Self.share(count, of: maximum))
            }
        }.frame(height: 4).accessibilityHidden(true)
    }
}

struct NativePollCard:View {
    let post:ChatPost
    @ObservedObject var model:NativeChatPreviewModel
    var embeddedInNotice = false
    var onUnavailable: (() -> Void)? = nil
    @StateObject private var website = NativeMessageWebsiteOpening()
    @State private var showing = false
    var body: some View {
        if post.isDeletedPoll {
            VStack(alignment: .leading, spacing: 8) {
                NativeMessageText(post: post, model: model)
                Text("This poll is no longer available.").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
            }
            .padding(16).frame(maxWidth: 520, alignment: .leading)
            .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            availableCard
        }
    }

    private var availableCard: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(model.pollIsOpen(post.props?.vote) ? "Poll" : "Poll results",systemImage:"chart.bar.xaxis").font(.caption.weight(.semibold)).foregroundColor(NativeChatColors.accent)
                Spacer()
                if post.props?.vote?.options.anonymous == true { Text("Anonymous").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                if let poll = post.props?.vote { NativePollClosingLabel(poll: poll, model: model).font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
            }
            NativeMessageText(post:post,model:model)
            if !embeddedInNotice { NativePollAttachmentView(post:post,model:model) }
            if let poll = post.props?.vote {
                let results = poll.results(at: model.scheduleNow)
                ForEach(results.prefix(3)) { result in
                    VStack(alignment: .leading, spacing: 5) {
                        NativePollResultRow(result: result, lineLimit: 2).font(.nativeInterface)
                        NativePollBar(count: result.choice.count, maximum: NativePollBar.maximum(of: poll))
                    }
                    NativePollChoiceLinks(text: result.choice.text) {
                        website.begin(model: model, post: post, destination: $0, source: .pollOption(result.choice.text))
                    }
                }
                NativeMessageWebsiteFeedback(opening: website, model: model)
                if results.count > 3 {
                    Text(NativeLocalizedStrings.count("%lld more options", Int64(results.count - 3)))
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                }
                HStack {
                    Text(poll.totalLabel).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                    Spacer()
                    if !embeddedInNotice { NativePollOwnerActions(model: model, post: post, inMenu: true) }
                    Button(model.pollIsOpen(poll) ? "Vote & results" : "View results") { showing = true }.buttonStyle(NativeToolbarButtonStyle()).disabled(!model.canReadPoll(post))
                }
            } else { Button("Load poll") { showing = true }.disabled(!model.canReadPoll(post)) }
        }.padding(16).frame(maxWidth:520,alignment:.leading).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
            .task(id: post.props?.vote?.options.expire_at) {
                if (post.props?.vote?.options.expire_at ?? 0) > 0 { await model.loadPollClockIfNeeded() }
            }
            .sheet(isPresented:$showing) { NativePollView(model:model,post:post,onUnavailable:onUnavailable) }
            .onDisappear { showing = false }
    }
}

struct NativePollView:View {
    @ObservedObject var model:NativeChatPreviewModel
    let post:ChatPost
    var onUnavailable: (() -> Void)? = nil
    /// The list that opened this poll, when a jump to the message would leave it in the way.
    var didJumpToSource: (() -> Void)? = nil
    @StateObject private var store = NativePollStore()
    @StateObject private var website = NativeMessageWebsiteOpening()
    @Environment(\.dismiss) private var dismiss
    @State private var newOption = ""
    @State private var pendingOption:String?
    @State private var attachmentOwner = UUID()
    static func isDuplicate(_ option: String, in poll: ChatPoll) -> Bool {
        let text = option.trimmingCharacters(in: .whitespacesAndNewlines)
        return poll.choices.contains { $0.text == text }
    }
    static func canAdd(_ option: String, to poll: ChatPoll) -> Bool {
        !option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && option.utf16.count <= 120 && !isDuplicate(option, in: poll)
    }
    /// The button and Return in the field share these checks.
    private func addOption(to poll: ChatPoll) {
        guard !store.busy, model.pollIsOpen(poll), Self.canAdd(newOption, to: poll) else { return }
        pendingOption = newOption.trimmingCharacters(in: .whitespacesAndNewlines)
        store.update(model: model, post: post, action: .addOption(newOption))
    }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Label("Poll",systemImage:"chart.bar.xaxis").labelStyle(NativeDialogTitleStyle()).nativeDialogTitle();Spacer()
                Button { store.refresh(model:model,post:post) } label: { Image(systemName:"arrow.clockwise") }.accessibilityLabel("Refresh poll").disabled(store.busy)
                Button { dismiss() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close poll").keyboardShortcut(.cancelAction).disabled(store.submitting)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            Divider().overlay(NativeChatColors.separator)
            ScrollView {
                VStack(alignment:.leading,spacing:18) {
                    NativeMessageText(post: store.details?.post ?? post, model: model).font(.system(size:22,weight:.semibold))
                    if let details = store.details {
                        NativePollAttachmentView(post: details.post, model: model)
                        let poll = details.poll
                        HStack(spacing:12) {
                            Text(model.pollIsOpen(poll) ? (poll.options.multiple ? "Choose one or more options" : "Choose one option") : "Poll closed")
                            if poll.options.anonymous { Text("Anonymous") }
                        }.font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                        NativePollClosingLabel(poll: poll, model: model).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                        let maximumCount = NativePollBar.maximum(of: poll)
                        ForEach(poll.results(at: model.scheduleNow)) { result in
                            option(result, poll: poll, maximumCount: maximumCount)
                        }
                        NativeMessageWebsiteFeedback(opening: website, model: model)
                        Text(poll.totalLabel).font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                        if model.pollIsOpen(poll),poll.options.add_option {
                            HStack {
                                TextField("Add an option",text:$newOption).textFieldStyle(.nativeDialog).accessibilityLabel("New poll option").disabled(store.submitting)
                                    .onSubmit { addOption(to: poll) }
                                Button("Add") { addOption(to: poll) }.disabled(store.busy || !Self.canAdd(newOption, to: poll))
                            }
                            if Self.isDuplicate(newOption, in: poll) { Text("This option is already in the poll.").font(.nativeDetail).foregroundColor(NativeChatColors.warning) }
                        }
                        NativePollOwnerActions(model: model, post: details.post, inMenu: false)
                            .disabled(store.busy)
                    }
                    if store.busy { ProgressView("Updating poll…") }
                    if let failure = store.failure { Text(failure).foregroundColor(NativeChatColors.warning).font(.nativeInterface);Button("Refresh poll") { store.refresh(model:model,post:post) }.disabled(store.busy) }
                }.padding(24)
            }
        }.frame(minWidth:540,idealWidth:620,maxWidth:820,minHeight:480,idealHeight:650,maxHeight:800)
            .foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .interactiveDismissDisabled(store.submitting)
            .task(id: model.accountGeneration) { await model.loadSchedulingClock() }
            .onAppear { model.pollAttachmentOwner = attachmentOwner;model.conversationLibraryVisible = true;store.refresh(model:model,post:post) }
            .onDisappear { store.clear();model.releasePollAttachmentPresentation(attachmentOwner);model.conversationLibraryVisible = false }
            .onChange(of:store.busy) { busy in
                if !busy,store.failure == nil,let pendingOption,store.details?.poll.choices.contains(where:{ $0.text == pendingOption }) == true {
                    if newOption.trimmingCharacters(in:.whitespacesAndNewlines) == pendingOption { newOption = "" };self.pendingOption = nil
                }
            }
            .onChange(of: store.problem) { problem in
                if problem == .unavailable, let onUnavailable { onUnavailable(); dismiss() }
            }
            .onChange(of:model.pollRevision) { _ in store.refresh(model:model,post:post) }
            .onReceive(model.collectionResyncs) { if $0 == model.accountGeneration { store.refresh(model:model,post:post) } }
            .onChange(of:model.canReadPoll(post)) { if !$0 { store.clear();dismiss() } }
            .onChange(of:model.connected) { if !$0 { dismiss() } }
            .onChange(of:model.selection) { if $0 != post.channel_id { dismiss() } }
            .onChange(of:model.selectedChannel?.encrypted) { if $0 != false { dismiss() } }
            .sheet(isPresented:Binding(get:{ model.pollAttachmentOwner == attachmentOwner && model.searchDocumentOwner == nil && model.documentPreviewIsPresented },set:{ if !$0,model.pollAttachmentOwner == attachmentOwner,model.searchDocumentOwner == nil { model.closeDocumentPreview() } })) { NativeDocumentPreview(model:model,didJumpToSource:{ dismiss();didJumpToSource?() }) }
            .sheet(isPresented:Binding(get:{ model.pollAttachmentOwner == attachmentOwner && model.searchImageOwner == nil && model.imageViewerPost != nil },set:{ if !$0,model.pollAttachmentOwner == attachmentOwner,model.searchImageOwner == nil { model.closeImageViewer() } })) { NativeImageViewer(model:model,didJumpToSource:{ dismiss();didJumpToSource?() }) }
    }
    private func option(_ result: ChatPollResult, poll: ChatPoll, maximumCount: Int) -> some View {
        let choice = result.choice
        let selected = model.userID.map { choice.voters?.contains($0) == true } ?? false
        let row = NativePollResultRow(result: result, selected: selected, multiple: poll.options.multiple).padding(14)
            .background(selected ? NativeChatColors.selected : NativeChatColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        return VStack(alignment: .leading, spacing: 8) {
            if result.rank != nil {
                row.accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                Button {
                    var ids = model.userID.map { poll.selected(by: $0) } ?? []
                    if selected { ids.removeAll { $0 == choice.id } }
                    else if poll.options.multiple { ids.append(choice.id) } else { ids = [choice.id] }
                    store.update(model: model, post: post, action: .vote(ids))
                } label: { row }
                .buttonStyle(.plain).disabled(store.busy || !model.canInteract)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            NativePollChoiceLinks(text: choice.text) {
                website.begin(model: model, post: store.details?.post ?? post, destination: $0, source: .pollOption(choice.text))
            }
            NativePollBar(count: choice.count, maximum: maximumCount)
            if !poll.options.anonymous,let voters = choice.voters,!voters.isEmpty {
                Text(voters.map { model.names[$0] ?? "User \($0)" }.joined(separator:", ")).font(.nativeDetail).foregroundColor(NativeChatColors.muted).textSelection(.enabled)
            }
        }
    }
}

private struct NativePollOwnerActions: View {
    @ObservedObject var model: NativeChatPreviewModel
    let post: ChatPost
    let inMenu: Bool

    private struct Review: Identifiable {
        let id = UUID()
        let post: ChatPost
        let account: Int
    }

    private struct Editor: Identifiable {
        let id = UUID()
        let details: ChatPollDetails
    }

    @State private var editRequest: Review?
    @State private var editor: Editor?
    @State private var closeReview: Review?
    @State private var deleteReview: Review?
    @State private var failure: String?

    /// The editor and the questions close with these buttons, so a short break in the connection must not remove them.
    private var presents: Bool { editRequest != nil || editor != nil || closeReview != nil || deleteReview != nil || failure != nil }

    var body: some View {
        Group {
            if model.canManagePoll(post) || presents {
                if inMenu {
                    Menu {
                        actions
                    } label: {
                        Label("Poll actions", systemImage: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton).tint(NativeChatColors.text)
                    .fixedSize()
                } else {
                    HStack { actions }.buttonStyle(NativeToolbarButtonStyle())
                }
            }
        }
        .disabled(editRequest != nil || model.pendingMessageActions.contains(post.id) || !model.canManagePoll(post))
        .task(id: editRequest?.id) {
            guard let request = editRequest else { return }
            defer { if editRequest?.id == request.id { editRequest = nil } }
            do {
                let details = try await model.pollDetailsForEditing(request.post)
                guard !Task.isCancelled, model.accountGeneration == request.account else { return }
                guard model.canManagePoll(details.post) else {
                    throw ChatPollError(NativeLocalizedStrings.text("The poll changed. Refresh before trying again."))
                }
                editor = Editor(details: details)
            } catch {
                if !Task.isCancelled { show(error, for: request, loading: true) }
            }
        }
        .sheet(item: $editor) { editor in
            NativePollComposer(model: model, channelID: editor.details.post.channel_id, editing: editor.details)
        }
        .alert("Close voting?", isPresented: presented($closeReview), presenting: closeReview) { review in
            Button("Cancel", role: .cancel) {}
            Button("Close voting", role: .destructive) {
                Task { @MainActor in
                    do { _ = try await model.updatePoll(review.post, action: .close) }
                    catch { show(error, for: review, about: .pollClosing(review.post.id)) }
                }
            }
        } message: { review in
            Text(verbatim: model.plainMessageText(review.post) + "\n\n" + NativeLocalizedStrings.text("People can still see results, but they can no longer vote or add options."))
        }
        .alert("Delete this poll?", isPresented: presented($deleteReview), presenting: deleteReview) { review in
            Button("Cancel", role: .cancel) {}
            Button("Delete poll", role: .destructive) {
                Task { @MainActor in
                    do { try await model.deletePoll(review.post, account: review.account) }
                    catch { show(error, for: review, about: .deletion(review.post.id)) }
                }
            }
        } message: { review in
            Text(verbatim: model.plainMessageText(review.post) + "\n\n" + NativeLocalizedStrings.text("This removes the poll and its results from the conversation."))
        }
        .alert("Poll actions", isPresented: presented($failure)) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: failure ?? "") }
        .onDisappear { editRequest = nil }
    }

    @ViewBuilder private var actions: some View {
        Button("Edit poll") { editRequest = currentReview() }
        Button("Close voting", role: .destructive) { closeReview = currentReview() }
        Button("Delete poll", role: .destructive) { deleteReview = currentReview() }
    }

    private func currentReview() -> Review? {
        guard model.canManagePoll(post), !model.pendingMessageActions.contains(post.id) else { return nil }
        return Review(post: post, account: model.accountGeneration)
    }

    private func show(_ error: Error, for review: Review, about: NativeSessionNotice.Subject? = nil, loading: Bool = false) {
        guard model.accountGeneration == review.account, loading || !(error is CancellationError) else { return }
        let text = (error as? ChatPollError)?.message ?? NativeChatPreviewModel.refusalMessage(error) ?? NativeLocalizedStrings.text(loading
            ? "Could not load this poll. Try again." : "Could not confirm this poll change. Refresh before trying again.")
        if model.canReadPoll(review.post) { failure = text }
        // Another conversation was opened meanwhile, so this alert is gone.
        else if !loading, model.selection != review.post.channel_id { model.reportOutcome(text, in: review.post.channel_id, about: about) }
    }

    private func presented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}

struct NativePollAttachmentView:View {
    let post:ChatPost
    @ObservedObject var model:NativeChatPreviewModel
    var body:some View {
        if model.canReadPollAttachment(post) {
            VStack(alignment:.leading,spacing:8) {
                NativeFileAttachmentCard(post:post,model:model)
                if post.file_props?.is_image == true {
                    Button { model.openPollImage(post) } label: { Label("Open image",systemImage:"photo") }.buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Open poll image: "+model.attachmentName(post))
                }
            }
        }
    }
}
