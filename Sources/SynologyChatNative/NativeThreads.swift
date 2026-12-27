import SwiftUI

struct NativeThreadEntry: Identifiable {
    var root: ChatPost
    var latest: ChatPost?
    var replyCount: Int?

    init(root: ChatPost, related: [ChatPost], deleted: Set<Int64>) {
        self.root = root
        let visible = related.filter { !deleted.contains($0.id) }
        latest = visible.max { $0.id < $1.id }
        // The server returns a preview, which cannot establish the total on its own.
        let minimumCount = Set(visible.map(\.id)).count
        if visible.count == related.count, let count = root.comment_count, count >= minimumCount {
            replyCount = count
        }
    }

    var id: Int64 { root.id }
    var activity: Double { max(root.update_at ?? root.create_at, latest?.create_at ?? 0) }
}

struct ChatThreadListChange {
    let channelID: Int64
    let postID: Int64
    let threadID: Int64?
    let deleted: Bool
}

/// Thread_list is scoped to one channel. Aggregate independent pages without changing the active chat.
@MainActor final class NativeThreadsStore: ObservableObject {
    @Published private(set) var entries: [NativeThreadEntry] = []
    @Published private(set) var loading = false
    @Published private(set) var failures: [Int64:String] = [:]
    enum Request { case refresh, more, retry }
    private var offsets: [Int64:Int] = [:]
    private var remaining: Set<Int64> = []
    // Presence means that the next read must rebuild this many raw results from offset zero.
    private var refreshDepth: [Int64:Int] = [:]
    var hasMore: Bool { !remaining.subtracting(failures.keys).isEmpty }
    /// Threads are sorted across conversations. Only when the conversation listed last is the only one
    /// with more can another page follow the loaded threads instead of moving the ones being read.
    var nextPageFollowsTheList: Bool { entries.last.map { remaining.subtracting(failures.keys) == [$0.root.channel_id] } == true }
    private var pendingChanges: Set<Int64> = []
    private var deletedPosts: Set<Int64> = []
    private var revision = UUID()
    private(set) var task: Task<Void,Never>?
    typealias Loader = (Int64,Int) async throws -> ChatThreadCollectionPage

    func clear() {
        task?.cancel(); task = nil; revision = UUID()
        pendingChanges = []; deletedPosts = []
        entries = []; offsets = [:]; remaining = []; refreshDepth = [:]; failures = [:]; loading = false
    }

    /// A confirmed change to a message already in the list, such as saving or pinning it.
    func update(_ post: ChatPost) {
        guard !deletedPosts.contains(post.id) else { return }
        var changed = false
        entries = entries.map { entry in
            guard entry.root.channel_id == post.channel_id else { return entry }
            var updated = entry
            if entry.id == post.id, !entry.root.isNewerRevision(than: post) { updated.root = post }
            else if let latest = entry.latest, latest.id == post.id, !latest.isNewerRevision(than: post) { updated.latest = post }
            else { return entry }
            changed = true
            return updated
        }
        // The page being read now may have left the server before this change.
        if changed, loading { pendingChanges.insert(post.channel_id) }
    }

    func receive(_ change: ChatThreadListChange, subscriptions: Set<Int64>?, using loader: @escaping Loader) {
        let id = change.channelID
        if let thread = change.threadID, let subscriptions,
           !subscriptions.contains(thread > 0 ? thread : change.postID),
           !entries.contains(where: { $0.root.channel_id == id && ($0.id == change.postID || $0.latest?.id == change.postID) }) { return }
        if change.deleted {
            deletedPosts.insert(change.postID)
            entries = entries.compactMap { entry in
                guard entry.root.channel_id == id else { return entry }
                if entry.id == change.postID { return nil }
                guard entry.latest?.id == change.postID || change.threadID == entry.id else { return entry }
                var updated = entry
                if updated.latest?.id == change.postID { updated.latest = nil }
                updated.replyCount = nil
                return updated
            }
        }
        pendingChanges.insert(id)
        if !loading { read([], using: loader) }
    }

    func load(channelIDs: [Int64], request: Request = .refresh, knownDeletedPosts: Set<Int64>? = nil, using loader: @escaping Loader) {
        let scope = Set(channelIDs.filter { $0 > 0 })
        let ids: Set<Int64>
        switch request {
        case .refresh:
            task?.cancel(); task = nil; revision = UUID(); loading = false
            entries.removeAll { !scope.contains($0.root.channel_id) }
            pendingChanges = []
            if let knownDeletedPosts { deletedPosts = knownDeletedPosts }
            offsets = offsets.filter { scope.contains($0.key) }
            failures = [:]
            refreshDepth = Dictionary(uniqueKeysWithValues: scope.map { ($0, offsets[$0] ?? 0) })
            remaining = scope
            ids = scope
        case .more:
            ids = scope.intersection(remaining).subtracting(failures.keys)
        case .retry:
            ids = scope.intersection(failures.keys)
        }
        guard !loading, !ids.isEmpty else { return }
        read(ids.sorted(), using: loader)
    }

    private func read(_ requested: [Int64], using loader: @escaping Loader) {
        let key = UUID()
        revision = key; loading = true
        task = Task {
            defer { if revision == key { loading = false; task = nil } }
            var initial = requested[...]
            while let id = initial.first ?? pendingChanges.min() {
                guard !Task.isCancelled, revision == key else { return }
                let requestedPage = initial.popFirst() != nil
                let changed = pendingChanges.remove(id) != nil
                let offset = offsets[id] ?? 0
                let append = requestedPage && refreshDepth[id] == nil
                if changed {
                    refreshDepth[id] = max(refreshDepth[id] ?? 0, offset + (append ? 1 : 0))
                }
                let replace = refreshDepth[id] != nil
                let depth = refreshDepth[id] ?? 0
                var next = replace ? 0 : offset
                var batch: [Int64:NativeThreadEntry] = [:]
                do {
                    var end: ChatSearchPagePosition
                    repeat {
                        let page = try await loader(id, next)
                        guard !Task.isCancelled, revision == key else { return }
                        end = ChatSearchPagePosition(start: next, returned: page.search_results.count, total: page.total)
                        next = end.offset
                        if pendingChanges.contains(id) {
                            // Restart from the head without losing a page the user just requested.
                            refreshDepth[id] = max(depth, next)
                            break
                        }
                        let deleted = deletedPosts
                        let replies = Dictionary(grouping: page.related_posts.filter {
                            $0.channel_id == id && $0.isReply && ($0.delete_at ?? 0) == 0
                        }, by: \.thread_id)
                        for root in page.search_results where root.channel_id == id && !root.isReply && (root.delete_at ?? 0) == 0 && !deleted.contains(root.id) {
                            batch[root.id] = NativeThreadEntry(root: root, related: replies[root.id] ?? [], deleted: deleted)
                        }
                    } while replace && end.hasMore && next < depth
                    if pendingChanges.contains(id) { continue }
                    // Publish the replacement only once all previously loaded pages for this conversation are ready.
                    let retained = entries.filter { !(replace && $0.root.channel_id == id) && batch[$0.id] == nil }
                    entries = (retained + batch.values).sorted { $0.activity == $1.activity ? $0.id > $1.id : $0.activity > $1.activity }
                    offsets[id] = next
                    refreshDepth[id] = nil
                    failures[id] = nil
                    if end.hasMore { remaining.insert(id) } else { remaining.remove(id) }
                } catch {
                    guard !Task.isCancelled, revision == key else { return }
                    if pendingChanges.contains(id) {
                        refreshDepth[id] = max(depth, offset + (append ? 1 : 0))
                        continue
                    }
                    if !ChatReadReceiptRetry.isTransient(error) {
                        entries.removeAll { $0.root.channel_id == id }
                        refreshDepth[id] = max(depth, offset)
                    }
                    failures[id] = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not load this conversation’s threads.")
                }
            }
        }
    }
}

struct NativeThreadsView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @StateObject private var store = NativeThreadsStore()
    @Environment(\.dismiss) private var dismiss
    @State private var channelID: Int64
    @State private var unreadOnly = false
    @State private var actionFailure: String?
    @State private var updating = false
    @State private var membershipRefresh: UUID?
    @State private var expandedMessages: Set<Int64> = []
    @State private var previewOwner = UUID()
    /// Zero shows every conversation.
    init(model: NativeChatPreviewModel, channelID: Int64 = 0) {
        self.model = model
        _channelID = State(initialValue: channelID)
    }
    private var scope: [Int64:Set<Int64>?] {
        let channels = model.channels.filter {
            $0.is_joined != false && $0.is_closed != true && !model.knownClosedChannelIDs.contains($0.id)
                && (channelID == 0 ? $0.subscribes?.isEmpty != true : $0.id == channelID)
        }
        return Dictionary(channels.map { ($0.id, $0.subscribes.map(Set.init)) }, uniquingKeysWith: { _, latest in latest })
    }
    private var visible:[NativeThreadEntry] {
        let channels = scope
        return store.entries.filter { entry in
            guard let subscriptions = channels[entry.root.channel_id] else { return false }
            return subscriptions?.contains(entry.id) != false && (!unreadOnly || unread(entry.root) > 0)
        }
    }
    private func unread(_ root:ChatPost) -> Int {
        model.unreadReplyCount(in: root)
    }
    private func markAllRead() {
        let ids = Set(scope.keys);updating = true;actionFailure = nil
        Task { @MainActor in
            defer { updating = false }
            do { try await model.markThreadsRead(in:ids) }
            catch is CancellationError { }
            catch { actionFailure = NativeLocalizedStrings.text("Some threads could not be marked as read. Refresh and try again.") }
        }
    }
    private var scopeTitle:String { channelID == 0 ? "All conversations" : model.channels.first(where:{ $0.id == channelID }).map(model.title) ?? "Conversation" }
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:12) {
                VStack(alignment:.leading,spacing:3) {
                    Text("Threads").nativeDialogTitle()
                    Text("Conversations you’re following").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                }
                Spacer()
                Button { membershipRefresh = UUID() } label: { Image(systemName:"arrow.clockwise") }
                    .accessibilityLabel("Refresh threads").disabled(updating || membershipRefresh != nil)
                Button { dismiss() } label: { Image(systemName:"xmark") }.accessibilityLabel("Close threads").keyboardShortcut(.cancelAction)
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            HStack {
                Menu {
                    Button("All conversations") { channelID = 0 }
                    Divider()
                    ForEach(model.channels) { channel in Button(model.title(channel)) { channelID = channel.id } }
                } label: { Text(scopeTitle) }.menuStyle(.borderlessButton).fixedSize().tint(NativeChatColors.text).accessibilityLabel("Threads conversation filter")
                    .padding(8).background(NativeChatColors.elevated).clipShape(RoundedRectangle(cornerRadius:NativeChatMetrics.controlRadius)).disabled(updating)
                Spacer()
                Button("Mark all as read") { markAllRead() }.buttonStyle(NativeToolbarButtonStyle())
                    .disabled(updating || membershipRefresh != nil || !model.hasUnreadThreads(in:Set(scope.keys)))
                Toggle("Unread only",isOn:$unreadOnly).toggleStyle(.checkbox).font(.nativeInterface)
            }.padding(.horizontal,20).padding(.bottom,16)
            Divider().overlay(NativeChatColors.separator)
            if let actionFailure { Text(actionFailure).font(.nativeInterface).foregroundColor(NativeChatColors.warning).padding(20) }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    if !store.failures.isEmpty {
                        Text("Could not load threads from \(store.failures.count) " + (store.failures.count == 1 ? "conversation." : "conversations."))
                            .font(.nativeInterface).foregroundColor(NativeChatColors.warning)
                        Button("Retry failed conversations") { load(.retry) }.disabled(store.loading || updating)
                    }
                    if visible.isEmpty && !store.loading && store.failures.isEmpty {
                        VStack(spacing:10) {
                            Image(systemName:"text.bubble").font(.system(size:28))
                            Text(unreadOnly ? "No unread threads in the loaded results." : "No threads to catch up on.")
                            if !unreadOnly { Text("Reply to a message or follow a thread to keep it here.").font(.nativeInterface) }
                        }.foregroundColor(NativeChatColors.muted).frame(maxWidth:.infinity).padding(.vertical,60)
                    }
                    ForEach(visible) { entry in threadRow(entry) }
                    if store.hasMore && !store.loading { Button("Load more threads") { load(.more) }.disabled(updating).frame(maxWidth:.infinity) }
                    if store.loading { ProgressView("Loading threads…").frame(maxWidth:.infinity).padding(20) }
                }.padding(20)
                    .background(NativeListEndObserver(canLoad: store.nextPageFollowsTheList && !store.loading && !updating) { load(.more, whileScrolling: true) })
            }
        }.frame(width:740,height:680).background(NativeChatColors.canvas)
            .foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .onAppear { model.watchCollection(previewOwner,channelID:nil);model.setConversationSheet(previewOwner,presented:true);model.conversationLibraryVisible = true;load() }
            .onReceive(model.collectionChanges) { change in
                if change.accountGeneration == model.accountGeneration, case .updated(let post) = change.state { store.update(post) }
            }
            .modifier(NativeListPreviews(model: model, owner: previewOwner, sourceContextLabel: "Thread", closeList: { dismiss() }))
            .task(id: membershipRefresh) {
                guard let request = membershipRefresh else { return }
                let previousScope = scope
                await model.refreshThreadCollectionChannels()
                guard !Task.isCancelled, membershipRefresh == request else { return }
                if scope == previousScope { load() }
                membershipRefresh = nil
            }
            .onChange(of:scope) { channels in
                load()
                if channelID > 0 && channels.isEmpty { channelID = 0 }
            }
            .onReceive(model.threadListChanges) { change in
                guard let subscriptions = scope[change.channelID] else { return }
                store.receive(change, subscriptions: subscriptions, using: model.threadCollection(channelID:offset:))
            }
            .onReceive(model.collectionResyncs) { epoch in if epoch == model.accountGeneration { load() } }
            .onDisappear { store.clear();model.stopWatchingCollection(previewOwner);model.setConversationSheet(previewOwner,presented:false);model.conversationLibraryVisible = false }
    }
    private func threadRow(_ entry:NativeThreadEntry) -> some View {
        let root = entry.root
        let channel = model.channels.first { $0.id == root.channel_id }
        return VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(channel.map(model.title) ?? "Unavailable conversation",systemImage:channel?.encrypted == true ? "lock" : "bubble.left.and.bubble.right")
                Spacer()
                if unread(root) > 0 { Text("\(unread(root)) unread").foregroundColor(NativeChatColors.unread).fontWeight(.semibold) }
            }.font(.system(size:11)).foregroundColor(NativeChatColors.muted)
            message(root, in: root)
            if let latest = entry.latest {
                HStack(alignment:.top,spacing:12) {
                    RoundedRectangle(cornerRadius:2).fill(NativeChatColors.selected).frame(width:3)
                    VStack(alignment:.leading,spacing:6) {
                        Text("LATEST REPLY").font(.system(size:9,weight:.bold)).tracking(0.7).foregroundColor(NativeChatColors.muted)
                        message(latest, in: root)
                    }
                }.fixedSize(horizontal:false,vertical:true)
            }
            HStack {
                Button(entry.replyCount.map { NativeLocalizedStrings.count("Open thread · %lld replies", Int64($0)) } ?? NativeLocalizedStrings.text("Open thread")) {
                    if model.navigateToThread(root, replyID: entry.latest?.id) {
                        dismiss()
                    }
                }.disabled(!model.canRead(root.channel_id) || updating || model.isEditingMessage)
                Spacer()
                if model.pendingMessageActions.contains(root.id) { ProgressView().controlSize(.small) }
                if model.collectionAllowsUnfollow(root) {
                    Button("Unfollow") {
                        updating = true
                        actionFailure = nil
                        Task {
                            defer { updating = false }
                            guard model.collectionAllowsUnfollow(root) else { return }
                            if !(await model.setThreadSubscription(root, enabled: false)) {
                                actionFailure = model.error ?? "Could not unfollow this thread. Refresh and try again."
                            }
                        }
                    }
                    .disabled(updating || !model.canAct(on: root) || model.followsThread(root) != true)
                    .help("Stop following this thread in your collection")
                }
                if !model.threadCardActions(root).isEmpty {
                    Menu { cardActions(root) } label: {
                        Image(systemName: "ellipsis").accessibilityLabel("More actions for this thread")
                    }.menuStyle(.borderlessButton).tint(NativeChatColors.muted).menuIndicator(.hidden).fixedSize().help("More actions for this thread")
                }
            }.buttonStyle(NativeToolbarButtonStyle()).font(.system(size:12))
        }.padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:10).stroke(NativeChatColors.separator))
            .contextMenu { cardActions(root) }
            .accessibilityElement(children: .contain).accessibilityIdentifier("thread-card-\(root.id)")
    }
    private func cardActions(_ root: ChatPost) -> some View {
        ForEach(model.threadCardActions(root)) { action in
            Button(LocalizedStringKey(action.title)) { change(root, action.change) }.disabled(updating || !action.enabled)
        }
    }
    private func change(_ root: ChatPost, _ change: NativeThreadCardAction.Change) {
        guard !updating else { return }
        let account = model.accountGeneration
        updating = true
        actionFailure = nil
        Task {
            defer { updating = false }
            guard model.accountGeneration == account, let current = store.entries.first(where: { $0.id == root.id })?.root else { return }
            if !(await model.applyThreadCardChange(change, to: current)), model.accountGeneration == account {
                actionFailure = model.error ?? NativeLocalizedStrings.text("Could not confirm this change. Refresh and try again.")
            }
        }
    }
    private func openImage(_ post: ChatPost) {
        guard !updating, model.canReadCollectionImage(post) else { return }
        model.openSearchImage(post, context: visible.flatMap { [$0.root] + [$0.latest].compactMap { $0 } }, owner: previewOwner, inCollection: true)
    }
    @ViewBuilder private func message(_ post:ChatPost, in root:ChatPost) -> some View {
        if model.channels.contains(where:{ $0.id == post.channel_id }) {
            HStack(spacing:7) {
                NativeUserIdentity(model:model,userID:post.creator_id,size:22,showsPresence:true)
                NativeAuthorName(model:model,userID:post.creator_id).font(.system(size:12,weight:.semibold))
                Text(model.formattedDate(post.date)).font(.system(size:10)).foregroundColor(NativeChatColors.muted)
            }
            if model.canRead(post.channel_id) {
                NativeMessageSummary(post: post, model: model, openImage: { openImage(post) },
                    openDocument: { model.openCollectionDocument(post, owner: previewOwner, playMedia: model.documentKind(post)?.isMedia == true) },
                    expandExcerpt: expandedMessages.contains(post.id) ? nil : { expandedMessages.insert(post.id) },
                    hashtagAction: .message, maximumImageWidth: 260,
                    showPollInConversation: {
                        if model.navigateToThread(root, replyID: post.isReply ? post.id : nil) { dismiss() }
                    }, closeList: { dismiss() }).font(.system(size:13))
            } else { Label(model.unreadableReason(post.channel_id,whenLocked:NativeLocalizedStrings.text("Unlock this conversation to read the thread.")),systemImage:"lock").font(.nativeInterface).foregroundColor(NativeChatColors.muted) }
        }
    }
    private func load(_ request: NativeThreadsStore.Request = .refresh, whileScrolling: Bool = false) {
        // A failed action stays reported until somebody asks for something themselves.
        if !whileScrolling { actionFailure = nil }
        store.load(channelIDs: Array(scope.keys), request: request, knownDeletedPosts: model.deletedPostIDs,
                   using: model.threadCollection(channelID:offset:))
    }
}
