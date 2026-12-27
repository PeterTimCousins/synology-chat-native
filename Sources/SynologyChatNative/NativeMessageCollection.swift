import SwiftUI

struct NativeMessageCollection: View {
    @ObservedObject var model: NativeChatPreviewModel
    var channelID:Int64? = nil
    var collectionPresented: Binding<Bool> = .constant(true)
    private var pinned:Bool { channelID != nil }
    /// The server cannot search text it holds only in encrypted form.
    private var searchable:Bool { !model.isEncryptedConversation(channelID) }
    private var title:String { pinned ? "Pinned messages" : "Saved messages" }
    @StateObject private var library = NativeConversationLibraryStore()
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var expandedMessages: Set<Int64> = []
    @State private var pinSort: ChatPinSort = .pinned
    @State private var actionError: String?
    @State private var updating = false
    private struct UnpinReview {
        let account: Int
        let post: ChatPost
    }
    @State private var unpinReview: UnpinReview?
    @State private var pendingThread: UUID?
    @State private var visible = false
    @State private var watchID = UUID()
    @State private var previewOwner = UUID()
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:12) {
                VStack(alignment:.leading,spacing:3) {
                    Text(title).nativeDialogTitle()
                    Text(channelID.flatMap { id in model.channels.first(where:{ $0.id == id }).map(model.title) } ?? "Your collection across conversations").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                }
                Spacer()
                Button { load(.refresh) } label: { Image(systemName:"arrow.clockwise") }.accessibilityLabel("Refresh " + title.lowercased()).disabled(updating)
                Button { closeCollection() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close " + title.lowercased()).keyboardShortcut(.cancelAction)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            HStack {
                if pinned {
                    Picker("Sort pinned messages", selection: $pinSort) {
                        ForEach(ChatPinSort.allCases) { Text($0.title).tag($0) }
                    }.fixedSize().disabled(updating)
                }
                if searchable {
                TextField(pinned ? "Find a pinned message" : "Find a saved message",text:$query).textFieldStyle(.nativeDialog)
                    .accessibilityLabel(pinned ? "Find a pinned message" : "Find a saved message").onSubmit { load() }.disabled(updating)
                Button("Search") { load() }.disabled(updating)
                } else { Spacer() }
            }.padding(.horizontal,20).padding(.bottom,16)
            Divider().overlay(NativeChatColors.separator)
            if let actionError { Text(actionError).font(.nativeInterface).foregroundColor(NativeChatColors.warning).padding(20) }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    if !library.loading && library.posts.isEmpty && library.failure == nil {
                        VStack(spacing:10) {
                            Image(systemName:pinned ? "pin" : "bookmark").font(.system(size:28))
                            Text(!library.searched ? "Enter a search and press Return." : query.isEmpty ? (pinned ? "Keep useful messages visible to this conversation." : "Keep useful messages here.") : (pinned ? "No matching pinned messages." : "No matching saved messages."))
                            if query.isEmpty { Text(pinned ? "Choose Pin message from a message’s menu." : "Choose Save message from a message’s menu.").font(.nativeInterface) }
                        }.foregroundColor(NativeChatColors.muted).frame(maxWidth:.infinity).padding(.vertical,60)
                    }
                    ForEach(library.posts) { post in messageRow(post) }
                    if let failure = library.failure {
                        Text(failure).foregroundColor(NativeChatColors.warning)
                        Button("Try again") { library.retry() }
                    }
                    if library.hasMore && !library.loading && library.failure == nil {
                        Button("Load more " + title.lowercased()) { load(.more) }.disabled(updating).frame(maxWidth:.infinity)
                    }
                    if library.loading { ProgressView("Loading " + title.lowercased() + "…").frame(maxWidth:.infinity).padding(20) }
                }.padding(20)
                    .background(NativeListEndObserver(canLoad: library.hasMore && !library.loading && library.failure == nil && !updating) { load(.more, whileScrolling: true) })
            }
        }.frame(width:700,height:650).background(NativeChatColors.canvas)
            .foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .alert("Unpin this message?", isPresented: Binding(
                get: { unpinReview != nil },
                set: { if !$0 { unpinReview = nil } }
            ), presenting: unpinReview) { review in
                Button("Cancel", role: .cancel) {}
                Button("Unpin", role: .destructive) { confirmUnpin(review) }
            } message: { _ in
                Text("The message will stay in the conversation.")
            }
            .onAppear { visible = true;model.watchCollection(watchID,channelID:channelID);model.setConversationSheet(watchID,presented:true);model.conversationLibraryVisible = true; load() }
            .onChange(of:model.channels) { _ in if let channelID,!model.canBrowsePinsAndFiles(channelID) { closeCollection() } }
            .onChange(of:model.encryptionUnlocked) { _ in if let channelID,!model.canBrowsePinsAndFiles(channelID) { closeCollection() } }
            .onChange(of:pinSort) { _ in load() }
            .onChange(of:query) { _ in unpinReview = nil;pendingThread = nil;closeOwnedPreviews();library.clear(); actionError = nil }
            .onReceive(model.collectionChanges) { change in
                model.closeCollectionPreviews(owner:previewOwner,changed:change)
                library.receive(change)
                if let review = unpinReview, reviewedPin(review) == nil { unpinReview = nil }
            }
            .onReceive(model.collectionResyncs) { epoch in
                guard epoch == model.accountGeneration else { return }
                library.recover(accountGeneration:epoch)
            }
            .onChange(of:model.accountGeneration) { _ in expandedMessages.removeAll();closeOwnedPreviews();library.clear();closeCollection() }
            .sheet(isPresented:Binding(get:{ model.searchImageOwner == previewOwner && model.imageViewerPost != nil },set:{ if !$0 { closeOwnedImage() } })) {
                NativeImageViewer(model:model,didJumpToSource:{ closeCollection() },sourceContextLabel:pinned ? "Pinned message" : "Saved message")
            }
            .sheet(isPresented:Binding(get:{ (model.searchDocumentOwner == previewOwner || model.collectionDocumentOwner == previewOwner) && model.documentPreviewIsPresented },set:{ if !$0 { closeOwnedDocument() } })) {
                NativeDocumentPreview(model:model,didJumpToSource:{ closeCollection() },sourceContextLabel:pinned ? "Pinned message" : "Saved message")
            }
            .onDisappear { unpinReview = nil;pendingThread = nil;expandedMessages.removeAll();visible = false;model.stopWatchingCollection(watchID);closeOwnedPreviews();library.clear();model.setConversationSheet(watchID,presented:false);model.conversationLibraryVisible = false }
    }
    private func messageRow(_ post:ChatPost) -> some View {
        let channel = model.channels.first { $0.id == post.channel_id }
        let expand: (() -> Void)? = expandedMessages.contains(post.id) ? nil : {
            expandedMessages.insert(post.id)
        }
        return VStack(alignment:.leading,spacing:12) {
            HStack(spacing:8) {
                Image(systemName:channel?.encrypted == true ? "lock" : "bubble.left.and.bubble.right")
                Text(channel.map(model.title) ?? "Unavailable conversation").fontWeight(.medium)
                if post.isReply { Text("· Thread reply") }
                if pinned, post.is_sticky == true { Label("Kept on top", systemImage: "arrow.up.to.line") }
                Spacer()
                if let saved = pinned ? post.last_pin_at : post.star_at, saved.isFinite, saved > 0 {
                    Text((pinned ? "Pinned " : "Saved ") + model.formattedDate(Date(timeIntervalSince1970:saved/1000),dateOnly:true))
                }
            }.font(.system(size:11)).foregroundColor(NativeChatColors.muted)
            if channel != nil {
                HStack {
                    NativeUserIdentity(model:model,userID:post.creator_id,size:24,showsPresence:true)
                    NativeAuthorName(model:model,userID:post.creator_id).font(.system(size:13,weight:.semibold))
                    Text(model.formattedDate(post.date)).font(.system(size:11)).foregroundColor(NativeChatColors.muted)
                }
                if model.canRead(post.channel_id) {
                    NativeMessageSummary(post:post,model:model,openImage:{ openImage(post) },openDocument:{ model.openCollectionDocument(post,owner:previewOwner,playMedia:model.documentKind(post)?.isMedia == true) }, expandExcerpt: expand,
                        showPollInConversation: { showInConversation(post) }, closeList: { closeCollection() })
                } else { Label(model.unreadableReason(post.channel_id,whenLocked:NativeLocalizedStrings.text("Unlock this conversation to read the saved message.")),systemImage:"lock").font(.nativeInterface).foregroundColor(NativeChatColors.muted) }
            }
            if pinned, !post.isReply, post.channel_id == channelID, model.canBrowsePinsAndFiles(post.channel_id) {
                NativeReplyCountButton(count: post.comment_count.flatMap { $0 >= 0 ? Int64($0) : nil }, latestReply: nil, unread: model.unreadReplyCount(in: post)) {
                    openPinnedThread(post)
                }.fixedSize().disabled(updating || pendingThread != nil || model.isEditingMessage)
            }
            HStack {
                Button("Show in conversation") { showInConversation(post) }.disabled(channel == nil || updating || model.isEditingMessage)
                Spacer()
                if model.pendingMessageActions.contains(post.id) { ProgressView().controlSize(.small) }
                let save = pinned && post.is_star != true
                Button(save ? "Save message" : "Remove from saved") {
                    changeBookmark(post, enabled: save)
                }.disabled(updating || pendingThread != nil || !model.canAct(on: post))
                if pinned {
                    if model.pinStateNeedsRefresh.contains(post.id) {
                        Button("Verify pin state") {
                            updating = true; actionError = nil
                            Task { let verified = await model.refreshPinState(post); updating = false; guard visible else { return }; if verified { actionError = nil } else { actionError = model.error } }
                        }.disabled(updating || model.pendingMessageActions.contains(post.id))
                    } else {
                        Button(post.is_sticky == true ? "Stop keeping on top" : "Keep on top") {
                            updating = true; actionError = nil
                            Task { let changed = await model.setPinSticky(post, enabled: post.is_sticky != true); updating = false; guard visible else { return }; if changed { actionError = nil } else { actionError = model.error } }
                        }.disabled(updating || !model.canKeepPinOnTop(post))
                    }
                    Button("Unpin") {
                        unpinReview = UnpinReview(account: model.accountGeneration, post: post)
                    }.disabled(updating || pendingThread != nil || !model.canPin(post))
                }
            }.font(.system(size:12)).buttonStyle(NativeToolbarButtonStyle())
        }.padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:10).stroke(NativeChatColors.separator))
            .accessibilityElement(children: .contain).accessibilityIdentifier("message-collection-post-\(post.id)")
    }
    private func reviewedPin(_ review: UnpinReview) -> ChatPost? {
        guard visible, collectionPresented.wrappedValue, model.accountGeneration == review.account,
              channelID == review.post.channel_id else { return nil }
        return library.posts.first { $0.id == review.post.id && $0.channel_id == channelID &&
            $0.isPinned && $0.last_pin_at == review.post.last_pin_at }
    }

    private func confirmUnpin(_ review: UnpinReview) {
        guard !updating, pendingThread == nil else { return }
        updating = true
        actionError = nil
        Task {
            defer { updating = false }
            guard let current = reviewedPin(review), model.canPin(current) else { return }
            let changed = await model.setPinned(current, enabled: false)
            guard visible, collectionPresented.wrappedValue, model.accountGeneration == review.account else { return }
            if !changed { actionError = model.error ?? "Could not confirm this change. Refresh and try again." }
        }
    }

    private func showInConversation(_ post: ChatPost) {
        if model.navigateToMessage(channelID: post.channel_id, postID: post.id, threadID: post.isReply ? post.thread_id : nil) { closeCollection() }
    }

    private func changeBookmark(_ post: ChatPost, enabled: Bool) {
        guard visible, collectionPresented.wrappedValue, !updating, pendingThread == nil,
              model.canAct(on: post) else { return }
        let account = model.accountGeneration
        updating = true
        actionError = nil
        Task {
            defer { updating = false }
            guard visible, collectionPresented.wrappedValue, model.accountGeneration == account,
                  let current = library.posts.first(where: { $0.id == post.id && $0.channel_id == post.channel_id }),
                  (current.is_star == true) != enabled else { return }
            let confirmed = await model.setBookmark(current, enabled: enabled)
            guard visible, collectionPresented.wrappedValue, model.accountGeneration == account else { return }
            if !confirmed { actionError = model.error ?? "Could not confirm this change. Refresh and try again." }
        }
    }

    private func closeCollection() {
        unpinReview = nil
        pendingThread = nil
        dismiss()
    }

    private func openPinnedThread(_ pin: ChatPost) {
        guard visible, collectionPresented.wrappedValue, pendingThread == nil, !updating else { return }
        let request = UUID()
        pendingThread = request
        actionError = nil
        Task {
            defer { if pendingThread == request { pendingThread = nil } }
            do {
                let root = try await model.pinnedThreadRoot(pin)
                guard visible, collectionPresented.wrappedValue, pendingThread == request, library.posts.contains(where: { $0.id == pin.id }) else { return }
                guard let root else { actionError = NativeLocalizedStrings.text("Message no longer available"); return }
                // The thread is already beside this list, so only the list is in the way.
                if model.threadRoot?.id == root.id { closeCollection();return }
                await model.openThread(root)
            } catch is CancellationError {
            } catch {
                if visible, collectionPresented.wrappedValue, pendingThread == request { actionError = error.localizedDescription }
            }
        }
    }

    private func load(_ action: NativeConversationLibraryStore.LoadAction = .replace, whileScrolling: Bool = false) {
        if action != .more { unpinReview = nil;closeOwnedPreviews() }
        // A failed action stays reported until somebody asks for something themselves.
        if !whileScrolling { actionError = nil }
        let pinned = pinned, channelID = channelID, pinSort = pinSort, model = model
        library.load(kind:pinned ? .pins : .bookmarks,query:query,channelID:channelID,action:action,pinSort:pinSort,accountGeneration:model.accountGeneration,knownDeletedPosts:model.deletedPostIDs) { text,offset,filters in
            if let channelID { return try await model.pinnedMessages(channelID:channelID,query:text,offset:offset,sort:pinSort) }
            return try await model.searchMessages(query:text,channelID:nil,offset:offset,filters:filters)
        }
    }
    private func closeOwnedImage() { if model.searchImageOwner == previewOwner { model.closeImageViewer() } }
    private func closeOwnedDocument() { if model.searchDocumentOwner == previewOwner || model.collectionDocumentOwner == previewOwner { model.closeDocumentPreview() } }
    private func closeOwnedPreviews() { model.closeCollectionPreviews(owner:previewOwner) }
    private func openImage(_ post:ChatPost) {
        guard !updating,model.canReadCollectionImage(post) else { return }
        model.openSearchImage(post,context:library.posts,owner:previewOwner,inCollection:true,hasMore:library.hasMore,loadMore:library.imageGalleryLoader())
    }
}
