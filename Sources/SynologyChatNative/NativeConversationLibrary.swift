import AppKit
import SwiftUI

/// A separate result context: browsing attachments must not replace the chat timeline.
@MainActor final class NativeConversationLibraryStore: ObservableObject {
    enum LoadAction { case replace, refresh, more }
    enum Kind: String, CaseIterable, Identifiable {
        case files = "Files", links = "Links", bookmarks = "Saved messages", pins = "Pinned messages"
        var id: String { rawValue }
        var tracksContentRevisions: Bool { self == .files || self == .links }
        var filters: ChatSearchFilters {
            var value = ChatSearchFilters()
            if self == .files { value.content = .file } else { value.attribute = self == .links ? .url : self == .pins ? .pin : .star }
            return value
        }
    }
    @Published private(set) var posts: [ChatPost] = []
    @Published private(set) var searched = false
    @Published private(set) var loading = false
    @Published private(set) var hasMore = false
    @Published private(set) var failure: String?
    /// Readable names in an encrypted conversation are sorted on this Mac, so another page can add files above the ones being read.
    var nextPageFollowsTheList: Bool { hasMore && !(context?.readableName != nil && context?.files?.sort == .name) }
    private var offset = 0
    private var wantedPages = 1
    private var revision = UUID()
    private var galleryScope = UUID()
    private var context: Request?
    private var consumedIDs: Set<Int64> = []
    private var contentVersions: [Int64: ChatPost] = [:]
    private var deletedIDs: Set<Int64> = []
    private var updates: [Int64: ChatPost] = [:]
    private var updateOrder: [Int64] = []
    private(set) var task: Task<Void, Never>?
    /// Something arrived during a load that may have missed it. One more read follows, and one is enough.
    private var needsRebase = false, followsUp = false
    typealias Loader = (String, Int, ChatSearchFilters) async throws -> ChatSearchPage
    private struct Request {
        let kind: Kind; let query: String; let channelID: Int64?
        let pinSort: ChatPinSort; var files: ChatLibraryFileOptions?; let account: Int?
        let loader: Loader
        var readableName: ((ChatPost) -> String?)?
        func sameScope(_ other: Request) -> Bool {
            kind == other.kind && query == other.query && channelID == other.channelID && pinSort == other.pinSort && files == other.files && account == other.account
        }
    }
    func clear() {
        task?.cancel(); task = nil; revision = UUID(); galleryScope = UUID(); context = nil
        posts = []; offset = 0; wantedPages = 1; searched = false; loading = false; hasMore = false; failure = nil
        consumedIDs = []; contentVersions = [:]; deletedIDs = []; updates = [:]; updateOrder = []; needsRebase = false
    }
    func load(kind: Kind, query: String, channelID: Int64?, action: LoadAction = .replace, pinSort: ChatPinSort = .pinned, fileOptions: ChatLibraryFileOptions? = nil, accountGeneration: Int? = nil, knownDeletedPosts: Set<Int64> = [], readableName: ((ChatPost) -> String?)? = nil, using loader: @escaping Loader) {
        let request = Request(kind:kind,query:query.trimmingCharacters(in:.whitespacesAndNewlines),channelID:channelID,pinSort:pinSort,files:fileOptions,account:accountGeneration,loader:loader,readableName:readableName)
        switch action {
        case .more:
            guard !loading, hasMore, context?.sameScope(request) == true else { return }
            wantedPages += 1
        case .refresh where context?.sameScope(request) == true:
            galleryScope = UUID()
            context = request
            deletedIDs.formUnion(knownDeletedPosts)
            posts.removeAll { $0.hasDeletedSource(in: deletedIDs) }
            reloadRequestedPages(request)
            return
        case .replace, .refresh:
            clear()
        }
        deletedIDs.formUnion(knownDeletedPosts)
        context = request
        fetch(request, rebase:false, delayed:false)
    }
    func receive(_ change: ChatCollectionChange) {
        guard let context, context.account == change.accountGeneration,
              context.channelID == nil || context.channelID == change.channelID else { return }
        let known = consumedIDs.contains(change.postID) || posts.contains { $0.id == change.postID }
        switch change.state {
        case .deleted:
            guard deletedIDs.insert(change.postID).inserted else { return }
            updates[change.postID] = nil; updateOrder.removeAll { $0 == change.postID }
            let previousCount = posts.count
            posts.removeAll { $0.hasDeletedSource(in: deletedIDs) }
            guard known || loading || posts.count != previousCount else { return }
        case .invalidated:
            guard known || loading else { return }
            // Ordinary messages keep arriving. Starting over for each of them would never finish.
            guard known else { if !followsUp { needsRebase = true }; return }
        case .updated(let post):
            guard post.id == change.postID, post.channel_id == change.channelID, !deletedIDs.contains(post.id),
                  known || eligible(post, context) else { return }
            if context.kind.tracksContentRevisions,
               contentVersions[post.id]?.isNewerRevision(than: post) == true || updates[post.id]?.isNewerRevision(than: post) == true { return }
            updates[post.id] = post; updateOrder.removeAll { $0 == post.id }; updateOrder.append(post.id)
            posts = reconciled(posts, context)
        }
        // Cancel the older page immediately; debounce the rebase, not invalidation.
        fetch(context, rebase:true, delayed:true)
    }
    /// Sorts the files that are already loaded, so a new order keeps every page.
    func reorder(_ files: ChatLibraryFileOptions) {
        guard var context, context.kind == .files, context.files != files else { return }
        context.files = files; self.context = context; galleryScope = UUID()
        if loading { fetch(context, rebase:true, delayed:false) } else { posts = reconciled(posts, context) }
    }
    func retry() {
        guard !loading, let context else { return }
        fetch(context,rebase:true,delayed:false)
    }
    func recover(accountGeneration: Int) {
        guard let context, context.account == accountGeneration else { return }
        reloadRequestedPages(context)
    }
    private func reloadRequestedPages(_ context: Request) {
        // Refresh query membership from the server. For sources in the loaded pages,
        // a dated content edit still takes precedence over an explicitly older snapshot.
        if context.kind.tracksContentRevisions {
            for post in updates.values where post.update_at != nil && consumedIDs.contains(post.id) {
                contentVersions[post.id] = post
            }
        }
        updates = [:]; updateOrder = []
        fetch(context,rebase:true,delayed:false)
    }
    /// The gallery pages this exact result set, including non-image file rows.
    /// A changed search/filter/refresh must invalidate an old viewer callback.
    func imageGalleryLoader() -> (() async throws -> ChatLibraryImagePage)? {
        guard let kind = context?.kind,[Kind.files,.bookmarks,.pins].contains(kind) else { return nil }
        let scope = galleryScope
        return { [weak self] in
            guard let self else { throw CancellationError() }
            @MainActor func settle() async throws {
                while let pending = self.task {
                    await pending.value
                    try Task.checkCancellation()
                    guard self.galleryScope == scope else { throw CancellationError() }
                }
                if let failure = self.failure { throw ChatTransferError(message:failure) }
            }
            guard self.galleryScope == scope,let context = self.context else { throw CancellationError() }
            if self.failure != nil {
                self.fetch(context,rebase:true,delayed:false)
                try await settle()
            } else {
                try await settle()
                if self.hasMore {
                    self.wantedPages += 1
                    self.fetch(context,rebase:false,delayed:false)
                    try await settle()
                }
            }
            guard self.galleryScope == scope else { throw CancellationError() }
            return ChatLibraryImagePage(posts:self.posts,hasMore:self.hasMore,cursor:self.offset)
        }
    }
    private func eligible(_ post: ChatPost, _ request: Request) -> Bool {
        guard (request.channelID == nil || post.channel_id == request.channelID), !post.hasDeletedSource(in: deletedIDs) else { return false }
        switch request.kind {
        case .files: return post.type == "file" && (request.files?.includes(post) ?? true)
        case .links: return post.props?.encrypted != true && !(post.url_props ?? []).isEmpty
        case .bookmarks: return post.is_star == true
        case .pins: return post.isPinned && !post.isReply
        }
    }
    private func reconciled(_ source: [ChatPost], _ request: Request) -> [ChatPost] {
        let returnedIDs = Set(source.map(\.id))
        var seen = Set<Int64>()
        var result = source.filter { eligible($0,request) && seen.insert($0.id).inserted }
        for id in updateOrder {
            guard let post = updates[id] else { continue }
            if let index = result.firstIndex(where: { $0.id == id }) {
                guard eligible(post,request) else { result.remove(at:index); continue }
                if request.kind == .links { result.remove(at:index);result.insert(post,at:0) }
                else { result[index] = post }
            } else if eligible(post,request), request.query.isEmpty || returnedIDs.contains(id) {
                if request.kind == .links { result.insert(post,at:0) } else { result.append(post) }
            }
        }
        if request.kind == .bookmarks {
            result.sort { let a = $0.star_at ?? 0,b = $1.star_at ?? 0; return a == b ? $0.id > $1.id : a > b }
        }
        if request.kind == .pins { result = request.pinSort.ordered(result) }
        if request.kind == .files, let files = request.files { result = files.ordered(result, readableName: request.readableName) }
        return result
    }
    // Retain dated edits when a source loses its URL or stops matching the file filter.
    // Only IDs in the currently loaded pages belong to this search.
    private func resolveContentVersions(_ rows: [ChatPost], rawIDs: Set<Int64>, request: Request) -> [ChatPost] {
        contentVersions = contentVersions.filter { rawIDs.contains($0.key) }
        let scoped = rows.filter { request.channelID == nil || request.channelID == $0.channel_id }
        for row in scoped where row.update_at != nil && rawIDs.contains(row.id) {
            if let known = contentVersions[row.id], known.isNewerRevision(than: row) { continue }
            contentVersions[row.id] = row
        }
        updateOrder.removeAll { id in
            guard let live = updates[id], contentVersions[id]?.isNewerRevision(than: live) == true else { return false }
            updates[id] = nil
            return true
        }
        return scoped.map { row in
            guard let newest = contentVersions[row.id], newest.isNewerRevision(than: row) else { return row }
            return newest
        }
    }

    private func fetch(_ request: Request, rebase: Bool, delayed: Bool, followsUp: Bool = false) {
        if rebase { needsRebase = false }
        self.followsUp = followsUp
        task?.cancel(); let key = UUID(); revision = key
        let next = rebase ? 0 : offset, pages = rebase ? wantedPages : 1
        let existing = rebase ? [] : posts
        let priorIDs = rebase ? Set<Int64>() : consumedIDs
        loading = true; searched = true; failure = nil
        task = Task {
            defer { if revision == key { loading = false; task = nil } }
            do {
                if delayed { try await Task.sleep(nanoseconds:150_000_000) }
                var rows = existing, rawIDs = priorIDs, position = next, more = false
                for _ in 0..<pages {
                    let page = try await request.loader(request.query,position,request.kind.filters)
                    guard !Task.isCancelled, revision == key else { return }
                    rows += page.search_results; rawIDs.formUnion(page.search_results.map(\.id))
                    let end = ChatSearchPagePosition(start:position,returned:page.search_results.count,total:page.total)
                    position = end.offset
                    more = end.hasMore
                    if !more { break }
                }
                guard !Task.isCancelled, revision == key else { return }
                if request.kind.tracksContentRevisions { rows = resolveContentVersions(rows, rawIDs: rawIDs, request: request) }
                posts = reconciled(rows,request); offset = position; consumedIDs = rawIDs; hasMore = more
                if needsRebase { fetch(context ?? request, rebase:true, delayed:true, followsUp:true) }
            } catch {
                guard !Task.isCancelled, revision == key else { return }
                failure = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Could not update these results. Refresh to try again.")
            }
        }
    }

}

struct NativeConversationLibrary: View {
    @ObservedObject var model: NativeChatPreviewModel
    let channelID: Int64
    let close: () -> Void
    @StateObject private var library = NativeConversationLibraryStore()
    @State private var kind = NativeConversationLibraryStore.Kind.files
    @State private var query = ""
    @State private var fileOptions = ChatLibraryFileOptions()
    @State private var watchID: UUID?
    /// The server cannot search, sort or list links in text it holds only in encrypted form.
    private var filesOnly: Bool { model.isEncryptedConversation(channelID) }
    private var linkEntries: [ChatLinkLibrary.Entry] { ChatLinkLibrary.entries(library.posts) }
    private var resultCountText: String {
        let count = kind == .links ? linkEntries.count : library.posts.count
        let noun = kind == .links ? (count == 1 ? "link" : "links") : fileOptions.category == .images ? (count == 1 ? "image" : "images") : (count == 1 ? "file" : "files")
        return "\(count) \(noun) shown"
    }
    private var title: String { model.channels.first(where: { $0.id == channelID }).map(model.title) ?? "Conversation" }
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:12) {
                VStack(alignment:.leading,spacing:3) {
                    Text(filesOnly ? "Files" : "Files & links").nativeDialogTitle()
                    Text(title).font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                }
                Spacer()
                Button { load(.refresh) } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel(filesOnly ? "Refresh files" : "Refresh files and links")
                Button(action: close) { Image(systemName:"xmark") }
                    .accessibilityLabel(filesOnly ? "Close files" : "Close files and links")
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            if !filesOnly {
            VStack(spacing: 10) {
                Picker("Content", selection: $kind) {
                    ForEach([NativeConversationLibraryStore.Kind.files, .links]) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                HStack {
                    TextField("Find in " + kind.rawValue.lowercased(), text: $query)
                        .textFieldStyle(.nativeDialog).onSubmit { load() }.accessibilityLabel("Find conversation content")
                    Button("Search") { load() }
                }
            }.padding(.horizontal, 20).padding(.bottom, 12)
            }
            if kind == .files {
                VStack(alignment: .leading, spacing: 6) {
                    if !filesOnly {
                        Picker("File type", selection: $fileOptions.category) {
                            ForEach(ChatLibraryFileOptions.Category.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    Picker("Sort files", selection: $fileOptions.sort) {
                        ForEach(ChatLibraryFileOptions.Sort.allCases) { Text($0.title).tag($0) }
                    }.help(filesOnly ? "File name order covers the files loaded so far." : "")
                }.padding(.horizontal, 20).padding(.bottom, 14)
            }
            if library.searched {
                Text(resultCountText)
                    .font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(.horizontal,20).padding(.bottom,10)
                    .accessibilityIdentifier("conversation-library-loaded-count")
            }
            Divider().overlay(NativeChatColors.separator)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    if (kind == .links ? linkEntries.isEmpty : library.posts.isEmpty) && !library.loading && library.failure == nil {
                        VStack(spacing:10) {
                            Image(systemName:kind == .files ? "doc.on.doc" : "link").font(.system(size:28))
                            Text(!library.searched ? "Enter a search and press Return." : query.isEmpty ? "No \(kind.rawValue.lowercased()) in this conversation yet." : "No matching \(kind.rawValue.lowercased()).")
                        }.foregroundColor(NativeChatColors.muted).frame(maxWidth:.infinity).padding(.vertical,60)
                    }
                    if kind == .links {
                        ForEach(linkEntries) { entry in
                            NativeLibraryLink(model: model, entry: entry) {
                                _ = model.navigateToMessage(channelID: channelID, postID: entry.post.id, threadID: entry.post.isReply ? entry.post.thread_id : nil)
                            }
                        }
                    } else { ForEach(library.posts) { post in row(post) } }
                    if let failure = library.failure {
                        Text(failure).foregroundColor(NativeChatColors.warning)
                        Button("Try again") { library.retry() }
                    }
                    if library.hasMore && !library.loading && library.failure == nil {
                        Button("Load more " + kind.rawValue.lowercased()) { load(.more) }.frame(maxWidth:.infinity)
                    }
                    if library.loading { ProgressView("Loading " + kind.rawValue.lowercased() + "…").frame(maxWidth:.infinity).padding(20) }
                }.padding(20)
                    .background(NativeListEndObserver(canLoad: library.nextPageFollowsTheList && !library.loading && library.failure == nil) { load(.more) })
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(NativeChatColors.canvas)
            .foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .onAppear {
                guard watchID == nil else { return }
                let id = UUID()
                watchID = id
                model.watchCollection(id, channelID: channelID)
                load()
            }
            .onChange(of:kind) { _ in load() }
            .onChange(of:fileOptions) { options in if kind == .files { if filesOnly { library.reorder(options) } else { load() } } }
            .onChange(of:query) { _ in library.clear() }
            .onReceive(model.collectionChanges) { change in library.receive(change) }
            .onReceive(model.collectionResyncs) { library.recover(accountGeneration:$0) }
            .onChange(of: model.channels) { _ in
                if !model.canBrowsePinsAndFiles(channelID) { close() }
            }
            .onChange(of: model.encryptionUnlocked) { _ in if !model.canBrowsePinsAndFiles(channelID) { close() } }
            .onChange(of: model.accountGeneration) { _ in close() }
            .onDisappear(perform: endLibrarySession)
            .onExitCommand(perform: close)
    }
    @ViewBuilder private func row(_ post: ChatPost) -> some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(alignment:.top,spacing:14) {
                if kind == .files {
                    if post.file_props?.is_image == true {
                        Button { model.openLibraryImage(post, context:library.posts,hasMore:library.hasMore,loadMore:library.imageGalleryLoader()) } label: {
                            NativeLibraryThumbnail(post:post,model:model)
                        }.buttonStyle(.plain).accessibilityLabel("View image: " + model.attachmentName(post))
                    } else {
                        Image(systemName:"doc.fill").font(.system(size:24)).foregroundColor(NativeChatColors.muted)
                            .frame(width:72,height:64).background(NativeChatColors.elevated).clipShape(RoundedRectangle(cornerRadius:8))
                    }
                }
                VStack(alignment:.leading,spacing:6) {
                    if kind == .files { Text(model.attachmentName(post)).font(.nativeHeading).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(model.attachmentName(post)) }
                    VStack(alignment: .leading, spacing: 2) {
                        NativeAuthorName(model: model, userID: post.creator_id).lineLimit(1)
                        HStack(spacing: 4) {
                            Text(model.formattedDate(post.date))
                            if post.isReply { Text("· Thread reply") }
                        }.lineLimit(1)
                    }.font(.system(size:11)).foregroundColor(NativeChatColors.muted)
                    if !post.message.isEmpty { NativeMessageText(post:post,model:model).font(.system(size:13)) }
                    NativeMessageSafetyNotice(post: post)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    if model.canPreviewDocument(post) {
                        Button(model.documentKind(post)?.isMedia == true ? "Play" : "Preview") {
                            model.openDocumentPreview(post, playMedia: true)
                        }
                    }
                    Button("Show in conversation") {
                        _ = model.navigateToMessage(channelID: channelID, postID: post.id, threadID: post.isReply ? post.thread_id : nil)
                    }.disabled(model.isEditingMessage)
                }
                HStack(spacing: 12) {
                    if model.downloading.contains(post.id) {
                        ProgressView().controlSize(.small)
                        Button("Cancel save") { NativeCancelSaveClick.perform { model.cancelDownload(postID: post.id) } }
                    } else {
                        Group {
                            Button("Save") { Task { await model.saveAttachment(post) } }
                            Button("Save & open") { Task { await model.saveAttachment(post, openAfterSaving: { NSWorkspace.shared.open($0) }) } }
                        }.disabled(!model.canStartSavingAttachment(post))
                    }
                    if kind == .files {
                        let saved = post.is_star == true
                        Button { Task { await model.setBookmark(post, enabled: !saved) } } label: { Image(systemName: saved ? "bookmark.fill" : "bookmark") }
                            .accessibilityLabel(saved ? "Remove from saved messages" : "Save message").help(saved ? "Remove from saved messages" : "Save message")
                            .disabled(!model.canAct(on: post))
                    }
                }
            }.font(.system(size:12)).buttonStyle(NativeToolbarButtonStyle())
        }.padding(16).background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:10).stroke(NativeChatColors.separator))
            .accessibilityElement(children: .contain).accessibilityIdentifier("conversation-library-post-\(post.id)")
    }
    private func endLibrarySession() {
        guard let id = watchID else { return }
        watchID = nil
        model.stopWatchingCollection(id)
        library.clear()
    }

    private func load(_ action: NativeConversationLibraryStore.LoadAction = .replace) {
        guard model.canBrowsePinsAndFiles(channelID) else { library.clear(); return }
        let options = fileOptions, kind = kind, model = model, channelID = channelID
        library.load(kind:kind,query:query,channelID:channelID,action:action,fileOptions:kind == .files ? options : nil,accountGeneration:model.accountGeneration,knownDeletedPosts:model.deletedPostIDs,readableName:filesOnly ? { [weak model] in model?.readableAttachmentName($0) } : nil) { text,offset,filters in
            if kind == .files { return try await model.conversationFiles(channelID:channelID,query:text,offset:offset,options:options) }
            return try await model.searchMessages(query:text,channelID:channelID,offset:offset,filters:filters)
        }
    }
}

private struct NativeLibraryThumbnail: View {
    let post: ChatPost
    @ObservedObject var model: NativeChatPreviewModel
    var body: some View {
        NativePostThumbnail(post: post, model: model) { image in
            ZStack {
                NativeChatColors.elevated
                if let image { NativeInlineImageView(image:image,label:"Image attachment: " + model.attachmentName(post)) }
                else { Image(systemName:"photo").foregroundColor(NativeChatColors.muted) }
            }
        }.frame(width:88,height:72).clipShape(RoundedRectangle(cornerRadius:8))
    }
}
