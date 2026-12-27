import SwiftUI

extension NativeChatPreviewModel {
    func archiveNameChoices(_ keys: [String], kind: ChatArchiveKind, query: String) -> [(key: String, title: String)] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesMembers = kind == .anonymous || kind == .chatbot
        let matchingMembers: Set<Int64> = usesMembers && !term.isEmpty
            ? Set(directory.lazy.filter { ChatNameFormat.matches($0, query: term) }.map(\.user_id))
            : []

        return keys.compactMap { key -> (key: String, title: String)? in
            var title = key
            var matchesMember = false
            if usesMembers {
                let parts = key.split(separator: ",", omittingEmptySubsequences: false)
                let ids = parts.compactMap { Int64($0) }
                if !ids.isEmpty, ids.count == parts.count {
                    title = ids.map { names[$0] ?? "User \($0)" }.sorted().joined(separator: ", ")
                    matchesMember = !matchingMembers.isDisjoint(with: ids)
                }
            }
            guard term.isEmpty || matchesMember || title.matchesName(term) else { return nil }
            return (key, title)
        }.sorted {
            let order = $0.title.localizedCaseInsensitiveCompare($1.title)
            return order == .orderedSame ? $0.key < $1.key : order == .orderedAscending
        }
    }
}

/// Archive IDs never enter the live timeline or any live-message action.
struct NativeArchivesView:View {
    @ObservedObject var model:NativeChatPreviewModel
    @ObservedObject private var deletions: ChatArchiveDeletionCoordinator
    @Environment(\.dismiss) private var dismiss
    /// Set when this view fills its own window instead of a sheet.
    private let window: NativeArchiveWindowTarget?
    @State private var kind:ChatArchiveKind = .private
    @State private var names:[String] = []
    @State private var name:String?
    @State private var archives:[ChatArchive] = []
    @State private var archive:ChatArchive?
    @State private var archiveEpoch = -1
    @State private var posts:[ChatPost] = []
    @State private var threadRoot:ChatPost?
    @State private var replies:[ChatPost] = []
    @State private var newerRepliesAvailable = false
    @State private var newerPostsAvailable = false
    @State private var repliesExhausted = false
    @State private var attachment:NativeArchiveAttachmentTarget?
    @State private var focusAttachmentID: Int64?
    @State private var showSearch = false
    @State private var searchText = ""
    @State private var jumpID:Int64?
    @State private var query = ""
    @State private var busy = false
    @State private var exhausted = false
    @State private var failure:String?
    @State private var task:Task<Void,Never>?
    @State private var request = UUID()
    @State private var listCheck:Task<Void,Never>?
    @State private var session = -1
    @State private var deleting: ChatArchive?
    @State private var unlockArchive: ChatArchive?
    @State private var showUnlock = false
    init(model: NativeChatPreviewModel, window: NativeArchiveWindowTarget? = nil) {
        self.model = model
        self.deletions = model.archiveDeletions
        self.window = window
        if case .conversation(let kind, let name) = window { _kind = State(initialValue: kind);_name = State(initialValue: name) }
    }
    static func minimumSize(_ window: NativeArchiveWindowTarget) -> CGSize { CGSize(width: window == .browser ? 760 : 560, height: 420) }
    /// The conversation this window belongs to. The browser has none.
    private var ownConversation: String? {
        if case .conversation(_, let name) = window { return name }
        return nil
    }
    /// Archives are ordinary requests, so they stay readable without live updates. Only deletion waits.
    private var reconnecting: Bool { window != nil && (model.liveStatus == .reconnecting || model.liveStatus == .connecting) }
    private func leave() {
        if let window { model.archiveWindows.close(window) } else { dismiss() }
    }
#if DEBUG
    private var fixtureMatch: ChatArchiveMatch?
    init(model: NativeChatPreviewModel, fixtureName: String, fixtureMatch: ChatArchiveMatch) {
        self.init(model:model)
        self.fixtureMatch = fixtureMatch
        _name = State(initialValue:fixtureName)
        _archives = State(initialValue:[fixtureMatch.archive])
    }
#endif
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Label { ownConversation == nil ? Text("Archive history") : Text(verbatim:model.archiveWindowTitle(window ?? .browser)) } icon:{ Image(systemName:"archivebox") }
                    .nativeDialogTitle().lineLimit(1)
                Spacer()
                if window == .browser {
                    Button("Open in new window") { if let name { model.showArchives(.conversation(kind,name)) } }.disabled(name == nil || busy)
                        .help("Open this conversation’s archive in its own window")
                }
                Button("Search & collections") { searchText = "";showSearch = true }.disabled(name == nil || !archives.contains(where:{ model.canReadArchive($0) }) || busy)
                Button { if reconnecting { refreshList(reporting:true) } else { reload() } } label:{ Image(systemName:"arrow.clockwise") }.accessibilityLabel("Refresh archive history")
                if window == nil { Button { dismiss() } label:{ Image(systemName:"xmark") }.accessibilityLabel("Close archive history").keyboardShortcut(.cancelAction) }
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            if ownConversation == nil {
                Picker("Archive category",selection:$kind) { ForEach(ChatArchiveKind.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).padding(.horizontal,20).padding(.bottom,16)
            }
            Divider()
            if !deletions.pending.isEmpty || deletions.recoveryError != nil {
                NativePendingArchiveDeletionsView(model: model, onResolved: { refreshList(reporting: true) }).padding(16)
                Divider()
            }
            if let failure { Text(failure).foregroundColor(NativeChatColors.warning).font(.nativeInterface).padding(12) }
            if reconnecting { ProgressView("Reconnecting…").controlSize(.small).padding(10) }
            if busy { ProgressView("Loading archive history…").padding(10) }
            HStack(spacing:0) {
                if ownConversation == nil {
                VStack {
                    TextField("Find archived conversation",text:$query).textFieldStyle(.nativeDialog).padding(12)
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:4) {
                            let choices = model.archiveNameChoices(names, kind: kind, query: query)
                            ForEach(choices, id: \.key) { item in
                                Button { chooseName(item.key) } label: {
                                    Text(item.title).font(.system(size:13,weight:.medium)).frame(maxWidth:.infinity,alignment:.leading).padding(10)
                                        .background(name == item.key ? NativeChatColors.surface : Color.clear).clipShape(RoundedRectangle(cornerRadius:8))
                                }.buttonStyle(.plain).disabled(busy)
                            }
                            if choices.isEmpty && !busy {
                                Text(names.isEmpty ? "No archived conversations" : "No matches")
                                    .foregroundColor(NativeChatColors.muted).padding(16)
                            }
                        }.padding(.horizontal,8)
                    }
                }.frame(width:230)
                Divider()
                }
                VStack(alignment:.leading,spacing:0) {
                    if let archive {
                        HStack {
                            Button(threadRoot == nil ? "Back to archive periods" : "Back to archived conversation") {
                                cancel();failure = nil
                                if threadRoot != nil {
                                    threadRoot = nil;replies = []
                                    if posts.isEmpty { chooseArchive(archive) }
                                } else { self.archive = nil;posts = [] }
                            }
                            Spacer()
                            deleteButton(archive)
                            VStack(alignment:.trailing,spacing:3) {
                                Text(model.archivePeriodPresentation(archive).identifier).font(.caption.weight(.medium))
                                Text(period(archive)).font(.nativeDetail).fixedSize(horizontal:false,vertical:true)
                            }.foregroundColor(NativeChatColors.muted).help(model.archivePeriodPresentation(archive).exactRange)
                        }.padding(14)
                        archiveMessages(archive)
                    } else {
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:12) {
                                if name == nil { Text("Choose an archived conversation").foregroundColor(NativeChatColors.muted).padding(24) }
                                else if archives.isEmpty && !busy { Text("No archive periods available").foregroundColor(NativeChatColors.muted).padding(24) }
                                ForEach(archives) { item in
                                    let presentation = model.archivePeriodPresentation(item)
                                    HStack(alignment: .top, spacing: 12) {
                                    Button { chooseArchive(item) } label: {
                                        VStack(alignment:.leading,spacing:8) {
                                            Text(presentation.summary).font(.nativeHeading)
                                            Text(presentation.identifier).font(.caption.weight(.medium)).foregroundColor(NativeChatColors.muted)
                                            Text(item.reasonTitle).font(.nativeInterface)
                                            Text("Archived by " + (model.names[item.props.trigger_user_id] ?? NativeLocalizedStrings.text("System User"))).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                            if let purpose = item.channelPurpose { Text(verbatim:purpose).font(.nativeInterface).fixedSize(horizontal:false,vertical:true) }
                                            if item.props.channel.encrypted { Label("Encrypted archive",systemImage:"lock").font(.nativeDetail) }
                                        }.frame(maxWidth:.infinity,alignment:.leading).padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                                    }.buttonStyle(.plain).disabled(busy || !item.isReadable || !presentation.isAvailable).accessibilityLabel("Open " + presentation.label).accessibilityValue(Text(verbatim:item.channelPurpose ?? "")).help(presentation.exactRange)
                                    deleteButton(item)
                                    }
                                }
                            }.padding(18)
                        }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            Divider()
            Text("Archived messages open read-only. Delete an archive period using its trash control. Unlock encrypted periods with your Chat encryption password.").font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(12)
        }.frame(minWidth:window.map { Self.minimumSize($0).width } ?? 940,maxWidth:window == nil ? 940 : .infinity,
                minHeight:window.map { Self.minimumSize($0).height } ?? 650,maxHeight:window == nil ? 650 : .infinity).foregroundColor(NativeChatColors.text).background(NativeChatColors.canvas).nativeChatAppearance().tint(NativeChatColors.accent)
            .onAppear {
                session = model.accountGeneration
#if DEBUG
                if let fixtureMatch { openResult(fixtureMatch); return }
#endif
                reload()
            }
            .onDisappear { cancel();listCheck?.cancel() }
            .onChange(of:kind) { _ in reload() }
            .onChange(of:model.archiveContentEpoch) { epoch in
                if archive?.props.channel.encrypted == true && archiveEpoch != epoch {
                    closePeriod()
                }
            }
            .onReceive(deletions.confirmed) { id in
                if archive?.id == id { closePeriod() } else if archives.contains(where:{ $0.id == id }) { showSearch = false }
                refreshList()
            }
            // Changes made while the connection was away are not announced afterwards.
            .onReceive(model.collectionResyncs) { if $0 == session { refreshList() } }
            .onReceive(model.archiveWindows.revisits) { if $0 == window { refreshList() } }
            .onChange(of:model.encryptionUnlocked) { if $0 { showUnlock = false } }
            .sheet(isPresented:$showUnlock,onDismiss:{
                if let requested = unlockArchive {
                    unlockArchive = nil
                    if model.canReadArchive(requested) { chooseArchive(requested) }
                    else if model.encryptionUnlocked { failure = "Could not unlock this archive period. Its encryption key may be unavailable." }
                }
            }) { NativeEncryptionUnlockView(model:model) }
            .sheet(item:$attachment) { target in
                if let name {
                    NativeArchiveAttachmentView(model:model,kind:kind,name:name,archive:target.archive,post:target.post,
                                                context:attachmentContext,rootID:threadRoot?.id,
                                                hasOlder:canPageGallery(.older), hasNewer:canPageGallery(.newer),
                                                loadPage: { direction, fromRoot in
                                                    try await extendGallery(target,direction:direction,fromRoot:fromRoot)
                                                }) { post in
                        showAttachmentSource(.init(archive:target.archive,post:post))
                        attachment = nil
                    }
                }
            }
            .sheet(isPresented:$showSearch) {
                if let name { NativeArchiveSearchView(model:model,kind:kind,name:name,scopes:archives,onOpen:openResult,initialQuery:searchText) }
            }
            .sheet(item: $deleting) { target in
                if let name { NativeArchiveDeletionView(model: model, archive: target, kind: kind, name: name, onDeleted: { refreshList(reporting: true) }) }
            }
            .onChange(of:model.connected) { if !$0 { leave() } }
            .onChange(of:model.accountGeneration) { if $0 != session { leave() } }
    }
    @ViewBuilder private func deleteButton(_ value: ChatArchive) -> some View {
        if model.canReviewArchiveDeletion(kind:kind) {
        Button(role: .destructive) { deleting = value } label: { Image(systemName: "trash") }
            .buttonStyle(NativeToolbarButtonStyle())
            .accessibilityLabel("Delete " + model.archivePeriodPresentation(value).label)
            .help("Permanently delete this archive period")
            .disabled(!model.archivePeriodPresentation(value).isAvailable || busy || reconnecting || deletions.busy || deletions.recoveryError != nil || deletions.pending.contains(where: { $0.id == value.id }))
        }
    }
    private func archiveMessages(_ source:ChatArchive)->some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment:.leading,spacing:16) {
                if let root = threadRoot {
                    Text("Archived thread").font(.nativeHeading)
                    archivedMessage(root,source:source,isRoot:true).id(root.id)
                    Divider()
                    if !repliesExhausted && !replies.isEmpty { Button("Load earlier archived replies") { loadReplies(source,root:root,earlier:true) }.disabled(busy) }
                    ForEach(replies) { archivedMessage($0,source:source,isRoot:false).id($0.id) }
                    if replies.isEmpty && !busy {
                        if repliesExhausted { Text("No archived replies in this period").foregroundColor(NativeChatColors.muted) }
                        else { Button("Try again") { loadReplies(source,root:root,earlier:false) } }
                    }
                } else {
                    if !exhausted && !posts.isEmpty { Button("Load earlier archived messages") { loadPosts(source,earlier:true) }.disabled(busy) }
                    if posts.isEmpty && !busy {
                        if exhausted { Text("No archived messages in this period").foregroundColor(NativeChatColors.muted) }
                        else { Button("Try again") { loadPosts(source,earlier:false) } }
                    }
                    ForEach(posts) { archivedMessage($0,source:source,isRoot:false).id($0.id) }
                }
                if canPageGallery(.newer) {
                    Button(threadRoot == nil ? "Load newer messages" : "Load newer replies") { loadNewerMessages(source) }
                }
            }.padding(18)
        }.onChange(of:jumpID) { value in
            if let value { proxy.scrollTo(value,anchor:.center);jumpID = nil }
        }
        }
    }
    private func archivedMessage(_ post:ChatPost,source:ChatArchive,isRoot:Bool)->some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                NativeAuthorName(model: model, userID: post.displayAuthorID).font(.nativeHeading)
                Text(model.formattedDate(post.date)).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
            }
            if (post.delete_at ?? 0) > 0 { Text("Message deleted").italic() }
            else if post.type == "system" {
                NativeArchivedNotice(notice:post,archive:source,model:model,loaded:posts + replies + (threadRoot.map { [$0] } ?? []),canOpen:!busy,searchHashtag:searchHashtag,open:openResult)
            }
            else {
                NativeArchivedMessageContent(post: post, archive: source, model: model, searchHashtag: searchHashtag)
                if model.canOpenArchiveAttachment(post,archive:source) {
                    NativeArchivedPicture(post:post,archive:source,model:model) { attachment = .init(archive:source,post:post) }
                    ArchiveAttachmentButton(filename: model.archiveFilename(post,archive:source),
                                            symbol: post.file_props?.is_image == true ? "photo" : "doc",
                                            focusRequested: focusAttachmentID == post.id,
                                            didFocus: { if focusAttachmentID == post.id { focusAttachmentID = nil } }) {
                        attachment = .init(archive:source,post:post)
                    }
                }
                if threadRoot == nil && !isRoot && (post.comment_count ?? 0) > 0 {
                    Button(NativeLocalizedStrings.count("%lld archived replies",Int64(post.comment_count ?? 0))) {
                        threadRoot = post;replies = [];repliesExhausted = false;newerRepliesAvailable = false;loadReplies(source,root:post,earlier:false)
                    }.disabled(busy).accessibilityLabel("Open archived replies to message \(post.id)")
                }
            }
        }.textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding(14).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
    }
    private func searchHashtag(_ tag:String) {
        guard !busy else { return }
        searchText = "#" + tag;showSearch = true
    }
    private var attachmentContext: [ChatPost] { threadRoot.map { [$0] + replies } ?? posts }

    private var readerPosts: [ChatPost] { threadRoot == nil ? posts : replies }
    private func canPageGallery(_ direction: ChatArchivePageDirection) -> Bool {
        guard !busy, let archive, let cursor = direction.boundary(of:readerPosts) else { return false }
        if direction == .newer {
            return (threadRoot == nil ? newerPostsAvailable : newerRepliesAvailable) && cursor < archive.post_id_end
        }
        return !(threadRoot == nil ? exhausted : repliesExhausted) && cursor > max(archive.post_id_start,threadRoot?.id ?? 0)
    }

    private func mergePage(_ page: [ChatPost], direction: ChatArchivePageDirection, reachedEnd: Bool, fromRoot: Bool = false) {
        if threadRoot != nil {
            // A thread root stays visible above a search result or recent replies. When starting at
            // the root, keep a contiguous window from there so no unseen replies get skipped.
            replies = ChatTimeline.merge(fromRoot ? [] : replies,page)
            if fromRoot { repliesExhausted = true }
            if direction == .older { repliesExhausted = reachedEnd } else { newerRepliesAvailable = !reachedEnd }
        } else {
            posts = ChatTimeline.merge(posts,page)
            if direction == .older { exhausted = reachedEnd } else { newerPostsAvailable = !reachedEnd }
        }
    }

    private func loadNewerMessages(_ source: ChatArchive) {
        guard let name, let cursor = readerPosts.last?.id, canPageGallery(.newer) else { return }
        let category = kind, rootID = threadRoot?.id
        run { id in
            let page = try await model.loadArchivePosts(kind:category,name:name,archive:source,anchor:cursor,direction:.newer,threadID:rootID)
            try Task.checkCancellation()
            guard request == id, threadRoot?.id == rootID, cursor == readerPosts.last?.id else { return }
            mergePage(page,direction:.newer,reachedEnd:page.isEmpty || page.last?.id == source.post_id_end)
        }
    }

    private func extendGallery(_ target: NativeArchiveAttachmentTarget, direction: ChatArchivePageDirection, fromRoot: Bool) async throws -> ChatPost? {
        let rootID = threadRoot?.id
        guard let archive, archive.hasSameContentScope(as:target.archive), let name, attachment?.id == target.id,
              canPageGallery(fromRoot ? .older : direction), !fromRoot || (rootID != nil && direction == .newer),
              let cursor = fromRoot ? rootID : direction.boundary(of:readerPosts) else { throw CancellationError() }
        let reader = request
        let page = try await model.adjacentArchiveImage(kind:kind,name:name,archive:archive,from:cursor,direction:direction,threadID:rootID)
        try Task.checkCancellation()
        guard reader == request, attachment?.id == target.id, self.archive?.hasSameContentScope(as:archive) == true,
              session == model.accountGeneration, model.canReadArchive(archive), rootID == threadRoot?.id,
              fromRoot || cursor == direction.boundary(of:readerPosts) else { throw CancellationError() }
        mergePage(page.posts,direction:direction,reachedEnd:page.exhausted,fromRoot:fromRoot)
        return page.image
    }

    private func showAttachmentSource(_ target: NativeArchiveAttachmentTarget) {
        guard let archive, archive.hasSameContentScope(as: target.archive),
              session == model.accountGeneration, !archive.props.channel.encrypted || archiveEpoch == model.archiveContentEpoch,
              let post = attachmentContext.first(where: { $0.id == target.post.id && $0.channel_id == target.post.channel_id }),
              model.canOpenArchiveAttachment(post,archive:archive) else { return }
        jumpID = post.id
        focusAttachmentID = post.id
    }

    private func openResult(_ match:ChatArchiveMatch) {
        guard model.canReadArchive(match.archive),model.archivePeriodPresentation(match.archive).isAvailable,let name else { return };let category = kind,epoch = model.archiveContentEpoch(of:match.archive)
        jumpID = nil;archive = match.archive;archiveEpoch = model.archiveContentEpoch;threadRoot = nil;posts = [];replies = []
        run { id in
            let result = try await model.archivedMessageContext(kind:category,name:name,match:match)
            try Task.checkCancellation();guard request == id else { return }
            guard model.archiveContentEpoch(of:match.archive) == epoch else { return }
            threadRoot = result.root
            if result.root != nil {
                replies = result.posts;repliesExhausted = false;newerRepliesAvailable = true
            } else {
                posts = result.posts;exhausted = false;newerPostsAvailable = true
            }
            jumpID = match.post.id
            if let file = result.posts.first(where:{ $0.id == match.post.id }),model.canOpenArchiveAttachment(file,archive:match.archive) {
                focusAttachmentID = file.id
            }
        }
    }
    private func loadReplies(_ value:ChatArchive,root:ChatPost,earlier:Bool) {
        guard let name else { return };let category = kind,before = earlier ? replies.first?.id : nil,epoch = model.archiveContentEpoch(of:value)
        run { id in
            let result = try await model.loadArchivePosts(kind:category,name:name,archive:value,anchor:before,threadID:root.id)
            try Task.checkCancellation();guard request == id else { return }
            guard model.archiveContentEpoch(of:value) == epoch else { return }
            replies = ChatTimeline.merge(earlier ? replies : [],result);repliesExhausted = result.isEmpty
        }
    }
    private func period(_ item:ChatArchive)->String {
        model.archivePeriodPresentation(item).summary
    }
    private func cancel() { focusAttachmentID = nil;request = UUID();task?.cancel();task = nil;busy = false }
    private func run(_ operation:@escaping @MainActor (UUID) async throws -> Void) {
        cancel();let id = request;busy = true;failure = nil
        task = Task { @MainActor in
            defer { if request == id { busy = false } }
            do { try await operation(id) }
            catch is CancellationError { }
            catch { if request == id { failure = "Could not load archive history. Refresh and try again." } }
        }
    }
    private func closePeriod() {
        cancel();attachment = nil;showSearch = false;posts = [];replies = [];threadRoot = nil;archive = nil
    }
    /// Reads the list again without moving the reader, unless the server no longer lists what is open.
    private func refreshList(reporting:Bool = false) {
        listCheck?.cancel()
        let category = kind,conversation = name,hadPeriods = !archives.isEmpty
        listCheck = Task { @MainActor in
            do {
                let current = try await model.loadArchiveNames(kind:category)
                var periods:[ChatArchive] = []
                if let conversation,current.contains(conversation) { periods = try await model.loadArchives(kind:category,name:conversation) }
                try Task.checkCancellation();guard kind == category else { return }
                if ownConversation == nil { names = current }
                if let conversation,name == conversation {
                    if ownConversation != nil,periods.isEmpty,hadPeriods { leave();return }
                    let isListed = { (old:ChatArchive) in periods.contains { $0.hasSameContentScope(as:old) } }
                    if let archive,!isListed(archive) { closePeriod() }
                    if !archives.allSatisfy(isListed) { showSearch = false }
                    archives = periods
                    if ownConversation == nil,!current.contains(conversation) { name = nil }
                }
                if reporting || archive == nil { failure = nil }
            } catch is CancellationError { }
            catch { if reporting,!Task.isCancelled { failure = "Could not load archive history. Refresh and try again." } }
        }
    }
    private func reload() {
        listCheck?.cancel();if deletions.recoveryError != nil { deletions.retryRecovery() }
        if let ownConversation { reloadConversation(ownConversation);return }
        name = nil;archive = nil;threadRoot = nil;replies = [];names = [];archives = [];posts = [];query = ""
        let category = kind
        run { id in let result = try await model.loadArchiveNames(kind:category);try Task.checkCancellation();guard request == id else { return };names = result }
    }
    /// Closes this window once the server no longer lists a conversation it was showing.
    private func reloadConversation(_ value:String) {
        let category = kind,hadPeriods = !archives.isEmpty
        archive = nil;threadRoot = nil;replies = [];archives = [];posts = []
        run { id in
            // Listing the names first also refreshes the permission to delete public archives.
            let names = try await model.loadArchiveNames(kind:category)
            let result = names.contains(value) ? try await model.loadArchives(kind:category,name:value) : []
            try Task.checkCancellation();guard request == id else { return }
            archives = result
            if result.isEmpty,hadPeriods { leave() }
        }
    }
    private func chooseName(_ value:String) {
        name = value;archive = nil;threadRoot = nil;replies = [];archives = [];posts = [];let category = kind
        run { id in let result = try await model.loadArchives(kind:category,name:value);try Task.checkCancellation();guard request == id else { return };archives = result }
    }
    private func chooseArchive(_ value:ChatArchive) {
        guard model.archivePeriodPresentation(value).isAvailable else { failure = "This archive's dates are unavailable. Refresh the archive list.";return }
        guard model.canReadArchive(value) else {
            // The password only opens the current keys, so asking for it again cannot help.
            if model.encryptionUnlocked { failure = "Could not unlock this archive period. Its encryption key may be unavailable." }
            else { unlockArchive = value;showUnlock = true }
            return
        }
        archive = value;archiveEpoch = model.archiveContentEpoch;threadRoot = nil;replies = [];posts = [];exhausted = false;newerPostsAvailable = false;loadPosts(value,earlier:false) }
    private func loadPosts(_ value:ChatArchive,earlier:Bool) {
        guard let name else { return };let category = kind,before = earlier ? posts.first?.id : nil,epoch = model.archiveContentEpoch(of:value)
        run { id in
            let result = try await model.loadArchivePosts(kind:category,name:name,archive:value,anchor:before)
            try Task.checkCancellation();guard request == id else { return }
            guard model.archiveContentEpoch(of:value) == epoch else { return }
            posts = ChatTimeline.merge(earlier ? posts : [],result);exhausted = result.isEmpty
        }
    }
}

/// Return keyboard focus to the selected file even when macOS keyboard navigation
/// excludes buttons from the normal Tab sequence.
struct ArchiveAttachmentButton: NSViewRepresentable {
    let filename: String
    let symbol: String
    let focusRequested: Bool
    let didFocus: () -> Void
    let open: () -> Void

    final class Button: NSButton {
        var open: (() -> Void)?
        var pendingFocus: (() -> Void)?
        override var acceptsFirstResponder: Bool { true }

        @objc func openAttachment() { open?() }
        /// With Keyboard Navigation off, macOS 27 ignores Space on a focused button.
        /// This button takes focus when the gallery closes, so it opens the file itself.
        override func keyDown(with event: NSEvent) {
            guard isEnabled, event.charactersIgnoringModifiers == " ",
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                super.keyDown(with: event)
                return
            }
            if !event.isARepeat { performClick(nil) }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            center.removeObserver(self, name: NSWindow.didEndSheetNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(scheduleFocus), name: NSWindow.didBecomeKeyNotification, object: window)
                center.addObserver(self, selector: #selector(scheduleFocus), name: NSWindow.didEndSheetNotification, object: window)
                scheduleFocus()
            }
        }
        @objc func scheduleFocus() {
            guard pendingFocus != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let finish = pendingFocus, let window, window.isKeyWindow,
                      window.attachedSheet == nil, window.makeFirstResponder(self) else { return }
                pendingFocus = nil
                finish()
            }
        }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.bezelStyle = .rounded
        button.imagePosition = .imageLeading
        button.lineBreakMode = .byTruncatingMiddle
        button.target = button
        button.action = #selector(Button.openAttachment)
        return button
    }
    func updateNSView(_ button: Button, context: Context) {
        button.title = filename
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.setAccessibilityLabel("Open archived attachment " + filename)
        button.open = open
        button.pendingFocus = focusRequested ? didFocus : nil
        button.scheduleFocus()
    }
    static func dismantleNSView(_ button: Button, coordinator: ()) {
        button.pendingFocus = nil
        button.open = nil
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Button, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        return CGSize(width: min(size.width, proposal.width ?? size.width), height: size.height)
    }
}


/// Links go to the opener that NativeArchivedMessageContent installs.
struct NativeArchiveMessageText: View {
    let text: String
    @ObservedObject var model: NativeChatPreviewModel
    var hashtagLinks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(ChatMessageFormatting.blocks(text).enumerated()), id: \.offset) { item in
                NativeFormattedMessageBlock(block: item.element, mentions: model.mentionNames, hashtagLinks: hashtagLinks)
            }
        }
    }
}
