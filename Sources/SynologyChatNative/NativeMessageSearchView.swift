import SwiftUI

struct NativeMessageSearchView: View {
    @ObservedObject var model: NativeChatPreviewModel
    @State private var hashtag: String?
    @State private var fixedChannelID: Int64?
    var backToHashtags: (() -> Void)? = nil
    /// Closes the list this search was opened from, which would otherwise cover the message.
    private let didOpenMessage: (() -> Void)?
    init(model: NativeChatPreviewModel, hashtag: String? = nil, fixedChannelID: Int64? = nil, backToHashtags: (() -> Void)? = nil, didOpenMessage: (() -> Void)? = nil) {
        self.model = model
        self.didOpenMessage = didOpenMessage
        _hashtag = State(initialValue: hashtag)
        _fixedChannelID = State(initialValue: fixedChannelID)
        self.backToHashtags = backToHashtags
        remembersSearch = hashtag == nil && fixedChannelID == nil && backToHashtags == nil
    }
    @Environment(\.dismiss) private var dismiss
    /// The general search returns as it was left. A tag's results belong to the tag browser.
    private let remembersSearch: Bool
    @State private var memoryRevision: UUID?
    @State private var scrollPosition = NativeSearchScrollPosition()
    @State private var query = ""
    @State private var allConversations = false
    @State private var filters = ChatSearchFilters()
    @State private var filtersExpanded = false
    @State private var pages = ChatMessageSearchResults()
    @State private var confirmedBookmarks: [Int64: Bool] = [:]
    private var results: [ChatPost] { pages.rows.filter(model.canReadSearchResult) }
    @State private var loading = false
    @State private var searched = false
    @State private var expandedResults: Set<Int64> = []
    @State private var failure: String?
    /// The rows shown are from before a refresh that has not finished.
    @State private var refreshesRows = false
    @State private var bookmarkFailure: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var revision = UUID()
    @State private var activeQuery: ChatSearchQuery?
    @State private var activeChannelID: Int64?
    /// The server cannot read encrypted messages, so searching only that conversation would
    /// fail. The person's own choice is kept for their next ordinary conversation.
    private var searchesEverywhere: Bool { allConversations || !canSearchSelection }
    private var canSearchSelection: Bool { model.selection.map(model.canSearchConversation) ?? false }
    private var hasReadableChannelScope: Bool {
        guard let activeQuery else { return false }
        let channels = activeQuery.filters.channelIDs
        if !channels.isEmpty { return channels.allSatisfy(model.canSearchConversation) }
        return activeChannelID.map(model.canSearchConversation) ?? false
    }
    @State private var submittedGlobalChannels: [Int64]?
    private struct GlobalCountRequest: Equatable {
        let query: ChatSearchQuery
        let account: Int
        let channelIDs: [Int64]
        let upperBound: Int
    }
    private struct CountPage: Equatable {
        let request: GlobalCountRequest?
        let offset: Int
    }
    @State private var globalCount: (request: GlobalCountRequest, value: Int)?

    private var globalSearchChannels: [Int64]? {
        guard activeChannelID == nil, activeQuery?.filters.channelIDs.isEmpty == true else { return nil }
        return model.readableSearchChannelIDs
    }

    private func globalCountRequest(channelIDs: [Int64]?, visibleCount: Int) -> GlobalCountRequest? {
        guard let query = activeQuery, let channelIDs, !channelIDs.isEmpty, channelIDs == submittedGlobalChannels,
              let total = pages.globalCountUpperBound(in: channelIDs, visibleCount: visibleCount) else { return nil }
        return GlobalCountRequest(query: query, account: model.accountGeneration, channelIDs: channelIDs, upperBound: total)
    }
    private func checkedTotal(for request: GlobalCountRequest?, visibleCount: Int) -> Int? {
        guard let globalCount, globalCount.request == request, globalCount.value >= visibleCount else { return nil }
        return globalCount.value
    }

    private var hasMoreReadableResults: Bool {
        guard pages.position.hasMore else { return false }
        let count = results.count
        let request = globalCountRequest(channelIDs: globalSearchChannels, visibleCount: count)
        return checkedTotal(for: request, visibleCount: count) != count
    }
    @State private var focused = false
    @State private var selection = NSRange(location:0,length:0)
    @State private var highlightedSuggestion: ChatSearchQuery.Suggestion?
    @State private var dismissedTrigger: ChatSearchCompletion.Trigger?
    @State private var pickedDate: (trigger: ChatSearchCompletion.Trigger, day: Date)?
    @State private var showDateCalendar = false
    @State private var calendarOrigin: ChatSearchCompletion.Trigger?
    @State private var previewOwner = UUID()
    private var searchUsers:[ChatSearchEntity] {
        model.directory.map { user in .init(id:user.user_id,label:model.names[user.user_id] ?? user.username ?? "User",aliases:[user.username,user.nickname].compactMap{$0}.filter{!$0.isEmpty},canMention:user.type == "human") }
    }
    private var searchChannels:[ChatSearchEntity] {
        model.channels.filter{ (fixedChannelID == nil || fixedChannelID == $0.id) && model.canSearchConversation($0.id) }.map { channel in .init(id:channel.id,label:model.title(channel),aliases:[model.title(channel),channel.name].filter{!$0.isEmpty}) }
    }
    private var rawTrigger:ChatSearchCompletion.Trigger? { ChatSearchCompletion.trigger(text:query,selection:selection) }
    private var trigger:ChatSearchCompletion.Trigger? {
        guard let value = rawTrigger,value != dismissedTrigger,!value.prefix.isEmpty || focused else { return nil };return value
    }
    private var dateTrigger: ChatSearchCompletion.Trigger? { trigger.flatMap { $0.dateOperator == nil ? nil : $0 } }
    private var suggestions:[ChatSearchQuery.Suggestion] { trigger.map{ChatSearchQuery.suggestions(token:$0.prefix,users:searchUsers,channels:searchChannels)} ?? [] }

#if DEBUG
    private var renderingFixture = false
    static func renderResultsFixture(model:NativeChatPreviewModel,results:[ChatPost]) -> Self {
        var view = Self(model:model);view._query = State(initialValue:"proposal");view._allConversations = State(initialValue:true)
        view._pages = State(initialValue:ChatMessageSearchResults(rows:results));view._searched = State(initialValue:true);view.renderingFixture = true;return view
    }
    static func renderFixture(model:NativeChatPreviewModel,query:String,caret:Int? = nil,selected:Int? = nil,fixedChannelID:Int64? = nil) -> Self {
        var view = Self(model:model,fixedChannelID:fixedChannelID)
        view._query = State(initialValue:query);view._selection = State(initialValue:NSRange(location:caret ?? query.utf16.count,length:0))
        if let selected, let trigger = ChatSearchCompletion.trigger(text: query, selection: .init(location: caret ?? query.utf16.count, length: 0)) {
            let options = ChatSearchQuery.suggestions(token: trigger.prefix, users: view.searchUsers, channels: view.searchChannels)
            if options.indices.contains(selected) { view._highlightedSuggestion = State(initialValue: options[selected]) }
        }
        view._focused = State(initialValue:true);view.renderingFixture = true;return view
    }
#endif
    var body: some View {
        let visibleSuggestions = suggestions
        let visibleResults = results
        let globalChannels = globalSearchChannels
        let countRequest = globalCountRequest(channelIDs: globalChannels, visibleCount: visibleResults.count)
        let checked = checkedTotal(for: countRequest, visibleCount: visibleResults.count)
        let hasMore = pages.position.hasMore && checked != visibleResults.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing:12) {
                if let backToHashtags { Button { backToHashtags() } label: { Label("Hashtags",systemImage:"chevron.left") }.buttonStyle(.plain) }
                Text(hashtag.map { "Messages tagged #" + $0 } ?? "Search messages").nativeDialogTitle()
                Spacer()
                NativeCloseButton { dismiss() }.keyboardShortcut(focused ? nil : .cancelAction).buttonStyle(NativeDialogButtonStyle())
            }.buttonStyle(NativeToolbarButtonStyle()).nativeDialogBar()
            HStack(spacing:10) {
                NativeSearchTextField(text: Binding(get: { query }, set: updateQuery),
                    selection: Binding(get: { selection }, set: { value in
                        if selection != value { highlightedSuggestion = nil; selection = value }
                    }), focused:$focused,placeholder:hashtag == nil ? "Words, phrases or search operators" : "Filter tagged messages",command:completionKey)
                    .frame(height:30)
                    .overlay(RoundedRectangle(cornerRadius:NativeChatMetrics.controlRadius).stroke(focused ? NativeChatColors.accent.opacity(0.65) : Color.clear))
                Button("Search") { search() }.buttonStyle(NativeSendButtonStyle()).disabled(hashtag == nil && filters.isEmpty && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding(.horizontal,20)
            if !visibleSuggestions.isEmpty,let displayedTrigger = trigger {
                NativeSearchSuggestions(suggestions:visibleSuggestions,selected:highlightedSuggestion.flatMap { visibleSuggestions.firstIndex(of: $0) }) { choose($0,using:displayedTrigger) }
                    .padding(.horizontal,20).padding(.top,8)
            }
            if let dateTrigger {
                let day = dateSelection(for: dateTrigger)
                HStack {
                    DatePicker(dateTrigger.dateOperator == "before:" ? "Before date" : "After date",selection:day,displayedComponents:.date).datePickerStyle(.field)
                    Button { calendarOrigin = dateTrigger; showDateCalendar = true } label: { Image(systemName:"calendar") }
                        .accessibilityLabel("Choose search date from calendar")
                        .popover(isPresented:$showDateCalendar,arrowEdge:.bottom) {
                            NativeSearchCalendar(day: day.wrappedValue, choose: { selected in
                                calendarOrigin = nil
                                chooseDate(dateTrigger, day: selected)
                                showDateCalendar = false
                            }, cancel: { showDateCalendar = false })
                        }
                    Button("Use date") { chooseDate(dateTrigger) }
                }.font(.nativeDetail).padding(.horizontal,20).padding(.top,8)
            }
            Text("Use from:, in:, has:, filetype:, before:, after:, @person or #tag.")
                .font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(.horizontal,20).padding(.top,8)
            if let fixedChannelID {
                Label("In " + channelTitle(fixedChannelID),systemImage:"bubble.left.and.bubble.right")
                    .font(.nativeInterface).foregroundColor(NativeChatColors.muted).padding(.horizontal,20).padding(.vertical,14)
            } else {
                Toggle("Search all conversations", isOn: Binding(get: { searchesEverywhere }, set: { value in
                    guard allConversations != value else { return }
                    allConversations = value
                    if searched { search() }
                }))
                    .toggleStyle(.switch).controlSize(.small).font(.nativeInterface).padding(.horizontal,20).padding(.vertical,12).disabled(!canSearchSelection)
                if !canSearchSelection, let selected = model.selectedChannel {
                    Text(selected.encrypted ? "Encrypted messages cannot be searched, so this looks in your other conversations."
                         : "This conversation cannot be searched, so this looks in your other conversations.")
                        .font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(.horizontal,20).padding(.bottom,12)
                }
            }
            DisclosureGroup(isExpanded:$filtersExpanded) {
                NativeSearchFilters(filters: Binding(get: { filters }, set: { value in
                    guard filters != value else { return }
                    filters = value
                    invalidateSearch()
                }), users:model.directory,nameFormat:model.nameFormat)
            } label: {
                Text(filters.isEmpty ? "Filters" : "Filters applied").font(.system(size:12,weight:.medium))
            }.padding(.horizontal,20).padding(.bottom,14)
            Divider().overlay(NativeChatColors.separator)
            if searched && (pages.position.offset > 0 || (!loading && failure == nil)) {
                let total = checked ?? pages.position.readableTotal(visibleCount: visibleResults.count, hasReadableChannelScope: hasReadableChannelScope)
                Text(NativeLocalizedStrings.count(total == nil ? "%lld messages shown" : "%lld results", Int64(total ?? visibleResults.count)))
                    .font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(.horizontal,20).padding(.top,8)
                    .accessibilityIdentifier("message-search-loaded-count")
            }
            if searched, fixedChannelID == nil, let activeChannelID, activeChannelID != model.selection,
               activeQuery?.filters.channelIDs.isEmpty == true {
                Text(NativeLocalizedStrings.object("Results from %@", channelTitle(activeChannelID)))
                    .font(.nativeDetail).foregroundColor(NativeChatColors.muted).padding(.horizontal,20).padding(.top,4)
            }
            if let failure = bookmarkFailure ?? failure { Label(failure,systemImage:"exclamationmark.triangle").font(.nativeInterface).foregroundColor(NativeChatColors.warning).textSelection(.enabled).padding(16) }
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !searched && !loading && failure == nil {
                        VStack(spacing:12) {
                            Image(systemName:"magnifyingglass").font(.system(size:30,weight:.light)).foregroundColor(NativeChatColors.muted)
                            Text("Find a message").font(.system(size:17,weight:.semibold))
                            Text("Search words, phrases, people or files.").font(.nativeInterface).foregroundColor(NativeChatColors.muted)
                        }.frame(maxWidth:.infinity).padding(.vertical,60)
                    }
                    if searched && visibleResults.isEmpty && !loading && !hasMore && failure == nil {
                        Text("No matching messages.").foregroundColor(NativeChatColors.muted).frame(maxWidth:.infinity).padding(.vertical,50)
                    }
                    ForEach(visibleResults) { post in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Label(channelTitle(post.channel_id),systemImage:"bubble.left.and.bubble.right").font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                Spacer()
                                let saved = confirmedBookmarks[post.id] ?? (post.is_star == true)
                                Button {
                                    changeBookmark(post, enabled: !saved)
                                } label: {
                                    Label(saved ? "Remove from saved" : "Save message", systemImage: saved ? "bookmark.fill" : "bookmark")
                                        .labelStyle(.iconOnly)
                                }
                                .buttonStyle(NativeToolbarButtonStyle())
                                .help(saved ? "Remove from saved" : "Save message")
                                .disabled(!model.canAct(on: post))
                                Button("Open message") { openMessage(post) }.font(.nativeDetail).buttonStyle(NativeLinkButtonStyle())
                                    .disabled(model.isEditingMessage || !model.canReadSearchResult(post))
                            }
                            HStack(spacing:10) {
                                let authorName = model.names[post.creator_id] ?? "User \(post.creator_id)"
                                NativeUserAvatar(avatars: model.avatars,
                                                 user: model.directory.first { $0.user_id == post.creator_id },
                                                 name: authorName, size: 28, presence: model.presence(post.creator_id))
                                VStack(alignment:.leading,spacing:3) {
                                    NativeAuthorName(model: model, userID: post.creator_id).font(.nativeHeading)
                                    Text(model.formattedDate(post.date)).font(.nativeDetail).foregroundColor(NativeChatColors.muted)
                                }
                            }
                            NativeMessageSummary(post:post,model:model,openImage:{ openImage(post) },openDocument:{ model.openSearchDocument(post,owner:previewOwner,playMedia:model.documentKind(post)?.isMedia == true) },
                                expandExcerpt: expandedResults.contains(post.id) ? nil : { expandedResults.insert(post.id) }, hashtagAction: .summary(open: searchResultHashtag),
                                showPollInConversation: { openMessage(post) }, closeList: closeAfterJump)
                            if post.isReply { Label("Thread reply",systemImage:"bubble.right").font(.nativeDetail).foregroundColor(NativeChatColors.muted) }
                        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            .background(NativeChatColors.surface).clipShape(RoundedRectangle(cornerRadius:12))
                            .overlay(RoundedRectangle(cornerRadius:12).stroke(NativeChatColors.separator))
                            .accessibilityElement(children:.contain).accessibilityIdentifier("message-search-post-\(post.id)")
                            .reportsSearchRow(post.id)
                    }
                    if hasMore && !loading { Button("More results") { search(more: true) }.buttonStyle(NativeDialogButtonStyle()).frame(maxWidth:.infinity) }
                    if loading { ProgressView("Searching messages…").frame(maxWidth: .infinity).padding(16) }
                }.padding(20)
                    .background(NativeListEndObserver(canLoad: hasMore && !loading && failure == nil) { search(more: true) })
            }
            .coordinateSpace(name: NativeSearchScrollPosition.space)
            .onPreferenceChange(NativeSearchScrollPosition.Rows.self) { [scrollPosition] in scrollPosition.update($0) }
            .onAppear {
                guard remembersSearch, let top = model.searchMemory.state?.topResult else { return }
                // The restored rows mount after this appearance pass.
                DispatchQueue.main.async { proxy.scrollTo(top, anchor: .top) }
            }
            }
        }.frame(width: 680, height: 640).background(NativeChatColors.canvas)
            .foregroundColor(NativeChatColors.text).tint(NativeChatColors.accent).nativeChatAppearance()
            .task(id: CountPage(request: countRequest, offset: pages.position.offset)) {
                guard !Task.isCancelled else { return }
                if let globalCount, globalCount.request == countRequest, globalCount.value >= visibleResults.count { return }
                globalCount = nil
                guard let request = countRequest,
                      let value = try? await model.globalSearchTotal(for: request.query, in: request.channelIDs, upperBound: request.upperBound),
                      value >= visibleResults.count, !Task.isCancelled else { return }
                globalCount = (request, value)
            }
            .onAppear {
#if DEBUG
                if renderingFixture { return }
#endif
                allConversations = fixedChannelID == nil && model.selection == nil;focused = true;if hashtag != nil { search() }
                restoreSearch()
            }
            .onChange(of:focused) { isFocused in
                if isFocused && activeQuery == nil { dismissedTrigger = nil }
            }
            .onChange(of:rawTrigger) { current in
                if current != dismissedTrigger { dismissedTrigger = nil }
            }
            .onChange(of:dateTrigger) { _ in pickedDate = nil;showDateCalendar = false }
            .onChange(of:showDateCalendar) { open in
                guard !open, let original = calendarOrigin else { return }
                calendarOrigin = nil
                // AppKit may select the whole field when dismissing its popover.
                // Restore the insertion point after that focus change has settled.
                DispatchQueue.main.async {
                    guard !showDateCalendar, let caret = original.caretAfterCalendarDismissal(text: query, current: selection) else { return }
                    selection = caret
                    dismissedTrigger = nil
                    focused = true
                }
            }
            .onChange(of:model.accountGeneration) { _ in invalidateSearch();dismiss() }
            .onChange(of:model.encryptionUnlocked) { unlocked in
                guard !unlocked, remembersSearch else { return }
                updateQuery("");filters = ChatSearchFilters();invalidateSearch()
                memoryRevision = model.searchMemory.revision
            }
            .onChange(of: globalChannels) { channels in
                // A previous global page may have skipped matches in a newly readable channel.
                guard let channels, channels != submittedGlobalChannels, model.connected else { return }
                search()
            }
            .onChange(of:model.channels) { _ in
                pages.removeAll { !model.canReadSearchResult($0) }
                if let fixedChannelID, !model.canSearchConversation(fixedChannelID) { invalidateSearch(); dismiss() }
                else if let activeQuery, !activeQuery.filters.channelIDs.isEmpty {
                    if !activeQuery.filters.channelIDs.allSatisfy(model.canSearchConversation) { invalidateSearch() }
                } else if let activeChannelID, !model.canSearchConversation(activeChannelID) { invalidateSearch() }
            }
            .onReceive(model.collectionChanges) { change in
                guard change.accountGeneration == model.accountGeneration else { return }
                switch change.state {
                case .deleted:
                    let shown = pages.rows.count
                    pages.removeAll { $0.hasDeletedSource(in: model.deletedPostIDs) }
                    // The next page starts at a number of matches, which is now one too many.
                    if pages.rows.count < shown, hasMore, !loading, let activeQuery { search(activeQuery, in: activeChannelID, keepingRows: true) }
                case .updated(let post):
                    if model.canReadSearchResult(post) { pages.replace(with: post) }
                    guard let saved = post.is_star, model.canReadSearchResult(post),
                          let row = pages.rows.first(where: { $0.id == post.id && $0.channel_id == post.channel_id }),
                          row.isReply == post.isReply, !row.isReply || row.thread_id == post.thread_id else { return }
                    let wasSaved = confirmedBookmarks[row.id] ?? (row.is_star == true)
                    confirmedBookmarks[row.id] = saved
                    if wasSaved && !saved, let filters = activeQuery?.filters, filters.attribute == .star || filters.attributes.contains(.star) {
                        // Removing a saved match shifts the server's offset for the next page.
                        search()
                    }
                case .invalidated: break
                }
            }
            .onReceive(model.searchMemory.becameStale) { keepsRows in
                if searched, let activeQuery { search(activeQuery, in: activeChannelID, keepingRows: keepsRows) }
            }
            .onChange(of: pages.rows.map(\.id)) { model.watchPosts(previewOwner, Set($0)) }
            .onDisappear { model.stopWatchingCollection(previewOwner);rememberSearch();searchTask?.cancel();closeOwnedImage();closeOwnedDocument() }
            .sheet(isPresented:Binding(get:{ model.searchImageOwner == previewOwner && model.imageViewerPost != nil },set:{ if !$0 { closeOwnedImage() } })) {
                NativeImageViewer(model:model,didJumpToSource:closeAfterJump)
            }
            .sheet(isPresented:Binding(get:{ model.searchDocumentOwner == previewOwner && model.documentPreviewIsPresented },set:{ if !$0 { closeOwnedDocument() } })) {
                NativeDocumentPreview(model:model,didJumpToSource:closeAfterJump)
            }
    }

    private func restoreSearch() {
        guard remembersSearch else { return }
        memoryRevision = model.searchMemory.revision
        guard let saved = model.searchMemory.state else { return }
        query = saved.query
        selection = NSRange(location: query.utf16.count, length: 0)
        filters = saved.filters; filtersExpanded = saved.filtersExpanded
        allConversations = saved.allConversations || model.selection == nil
        activeQuery = saved.activeQuery; activeChannelID = saved.activeChannelID
        // A search from an encrypted conversation covered everything without the switch. Keep that scope when an ordinary conversation is open now.
        if searched(saved, everywhere: activeQuery), canSearchSelection { allConversations = true }
        submittedGlobalChannels = saved.submittedGlobalChannels
        confirmedBookmarks = saved.confirmedBookmarks; expandedResults = saved.expandedResults
        pages = saved.pages; searched = saved.searched
        // Messages may have been deleted or left with their conversation while search was closed.
        pages.removeAll { !model.canReadSearchResult($0) }
        dismissedTrigger = rawTrigger
        // The searched conversation may have been left or closed since. Keep the text, not a scope that fails.
        if let activeChannelID, activeQuery?.filters.channelIDs.isEmpty != false, !model.canSearchConversation(activeChannelID) {
            invalidateSearch(); return
        }
        if saved.needsSearch, let activeQuery { search(activeQuery, in: activeChannelID, keepingRows: saved.keepsRows) }
    }

    private func searched(_ saved: NativeSearchMemory.State, everywhere query: ChatSearchQuery?) -> Bool {
        saved.searched && saved.activeChannelID == nil && query?.filters.channelIDs.isEmpty == true
    }

    private func rememberSearch() {
        guard remembersSearch, let memoryRevision else { return }
        model.searchMemory.remember(.init(query: query, allConversations: allConversations, filters: filters,
            filtersExpanded: filtersExpanded, pages: pages, searched: searched, confirmedBookmarks: confirmedBookmarks,
            expandedResults: expandedResults, activeQuery: activeQuery, activeChannelID: activeChannelID,
            submittedGlobalChannels: submittedGlobalChannels, topResult: scrollPosition.topResult,
            needsSearch: searched && (refreshesRows || (pages.position.offset == 0 && (loading || failure != nil))), keepsRows: refreshesRows), revision: memoryRevision)
    }

    private func openMessage(_ post: ChatPost) {
        if model.navigateToMessage(channelID: post.channel_id, postID: post.id, threadID: post.isReply ? post.thread_id : nil) { closeAfterJump() }
    }
    /// A list behind this search would cover the message too.
    private func closeAfterJump() { dismiss();didOpenMessage?() }

    private func changeBookmark(_ post: ChatPost, enabled: Bool) {
        let account = model.accountGeneration, expected = revision
        Task { @MainActor in
            guard account == model.accountGeneration, expected == revision, model.canReadSearchResult(post),
                  pages.rows.contains(where: { $0.id == post.id && $0.channel_id == post.channel_id }),
                  model.canAct(on: post), (confirmedBookmarks[post.id] ?? (post.is_star == true)) != enabled else { return }
            bookmarkFailure = nil
            let confirmed = await model.setBookmark(post, enabled: enabled)
            if !confirmed, account == model.accountGeneration, expected == revision {
                bookmarkFailure = model.error
            }
        }
    }

    private func searchResultHashtag(_ target: NativeHashtagDestination) {
        guard target.channelID == model.selection, model.canSearchConversation(target.channelID) else { return }
        invalidateSearch()
        hashtag = nil
        fixedChannelID = nil
        filters = ChatSearchFilters()
        allConversations = false
        query = "#" + target.name
        selection = NSRange(location: query.utf16.count, length: 0)
        search()
    }

    private func updateQuery(_ value: String) {
        guard !query.utf8.elementsEqual(value.utf8) else { return }
        query = value
        highlightedSuggestion = nil
        dismissedTrigger = nil
        invalidateSearch()
    }

    private func invalidateSearch() {
        closeOwnedImage()
        closeOwnedDocument()
        searchTask?.cancel(); revision = UUID()
        loading = false; searched = false; refreshesRows = false; pages = ChatMessageSearchResults(); failure = nil
        confirmedBookmarks.removeAll(); bookmarkFailure = nil
        expandedResults.removeAll()
        activeQuery = nil;activeChannelID = nil;submittedGlobalChannels = nil
    }
    private func closeOwnedImage() { if model.searchImageOwner == previewOwner { model.closeImageViewer() } }
    private func closeOwnedDocument() { if model.searchDocumentOwner == previewOwner { model.closeDocumentPreview() } }
    private func openImage(_ post:ChatPost) {
        guard !loading,model.canReadSearchImage(post) else { return }
        model.openSearchImage(post,context:results,owner:previewOwner,hasMore:hasMoreReadableResults,loadMore:{ try await loadMoreImages() })
    }
    @MainActor private func loadMoreImages() async throws -> ChatLibraryImagePage {
        guard model.searchImageOwner == previewOwner,!loading,let activeQuery else { throw CancellationError() }
        guard hasMoreReadableResults else { return .init(posts:results,hasMore:false,cursor:pages.position.offset) }
        let expected = revision,epoch = model.accountGeneration,next = pages.position.offset
        loading = true;defer { if revision == expected { loading = false } }
        let page = try await model.readableMessageSearchPage(query:activeQuery.keyword,channelID:activeChannelID,offset:next,hashtag:hashtag,filters:activeQuery.filters)
        try Task.checkCancellation()
        guard revision == expected,model.accountGeneration == epoch,model.searchImageOwner == previewOwner else { throw CancellationError() }
        applySearchPage(page)
        failure = nil
        return .init(posts:results,hasMore:hasMoreReadableResults,cursor:pages.position.offset)
    }

    private func applySearchPage(_ page: ReadableMessageSearchPage) {
        pages.append(page)
        let readable = results
        model.reconcileSearchDocument(owner: previewOwner, results: readable)
    }

    private func channelTitle(_ id: Int64) -> String {
        model.channels.first(where: { $0.id == id }).map(model.title) ?? "Conversation \(id)"
    }
    private func choose(_ suggestion:ChatSearchQuery.Suggestion,using captured:ChatSearchCompletion.Trigger? = nil,requiresCurrentSuggestion:Bool = true) {
        guard let trigger = captured ?? trigger else { return }
        if requiresCurrentSuggestion {
            let current = ChatSearchQuery.suggestions(token: trigger.prefix, users: searchUsers, channels: searchChannels)
            guard current.contains(where: { $0.id == suggestion.id && $0.label == suggestion.label && $0.replacement == suggestion.replacement }) else { return }
        }
        guard let edit = ChatSearchCompletion.applying(suggestion,trigger:trigger,text:query,selection:selection) else { return }
        updateQuery(edit.text);selection = edit.selection;highlightedSuggestion = nil;focused = true
    }
    private func dateSelection(for token: ChatSearchCompletion.Trigger) -> Binding<Date> {
        Binding(get: {
            if let pickedDate, pickedDate.trigger == token { return pickedDate.day }
            return token.existingFilterDate ?? ChatSearchFilters.localCalendar.startOfDay(for: Date())
        }, set: { day in pickedDate = (token, day) })
    }

    private func chooseDate(_ token: ChatSearchCompletion.Trigger, day: Date? = nil) {
        let c = ChatSearchFilters.localCalendar,parts = c.dateComponents([.year,.month,.day],from:day ?? dateSelection(for: token).wrappedValue)
        guard let op = token.dateOperator,let year = parts.year,let month = parts.month,let day = parts.day else { return }
        let value = op+String(format:"%04d-%02d-%02d",year,month,day)
        choose(.init(id:value,label:value,replacement:value),using:token,requiresCurrentSuggestion:false)
    }
    private func completionKey(_ key:NativeSearchFieldCommand) -> Bool {
        let options = suggestions
        let selectedSuggestion = highlightedSuggestion.flatMap { options.firstIndex(of: $0) }
        switch key {
        case .previous, .next, .previousPage, .nextPage, .tab, .backtab:
            if key == .tab, let dateTrigger, dateTrigger.prefix == dateTrigger.dateOperator { chooseDate(dateTrigger); return true }
            guard !options.isEmpty else { return false }
            let offset: Int
            switch key {
            case .previousPage: offset = -10
            case .nextPage: offset = 10
            case .previous: offset = -1
            case .backtab: offset = selectedSuggestion == nil ? 1 : -1
            default: offset = 1
            }
            let rows: [Int?] = options.indices.flatMap { options[$0].hasMoreInGroup ? [$0, nil] : [$0] }
            highlightedSuggestion = ChatSuggestionNavigation.selection(in: rows, from: selectedSuggestion, moving: offset).map { options[$0] }
            return true
        case .submit:
            if let dateTrigger, dateTrigger.prefix == dateTrigger.dateOperator { chooseDate(dateTrigger) }
            else if let selectedSuggestion,options.indices.contains(selectedSuggestion) { choose(options[selectedSuggestion]) }
            else { search() }
            return true
        case .cancel:
            if trigger != nil && (!options.isEmpty || dateTrigger != nil) { dismissedTrigger = rawTrigger;highlightedSuggestion = nil }
            else { dismiss() }
            return true
        }
    }

    private func search(more: Bool = false) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || hashtag != nil || !filters.isEmpty else { return }
        let parsed:ChatSearchQuery
        let channelID:Int64?
        if more {
            guard !loading,hasMoreReadableResults,let activeQuery else { return }
            parsed = activeQuery;channelID = activeChannelID
        } else {
            do { parsed = try ChatSearchQuery.parse(text,base:filters,users:searchUsers,channels:searchChannels,fixedChannelID:fixedChannelID) }
            catch { failure = (error as? LocalizedError)?.errorDescription; return }
            channelID = fixedChannelID ?? (searchesEverywhere ? nil : model.selection)
            activeQuery = parsed;activeChannelID = channelID
            submittedGlobalChannels = channelID == nil && parsed.filters.channelIDs.isEmpty ? model.readableSearchChannelIDs : nil
            dismissedTrigger = rawTrigger;highlightedSuggestion = nil
        }
        search(parsed, in: channelID, more: more)
    }

    private func search(_ parsed: ChatSearchQuery, in channelID: Int64?, more: Bool = false, keepingRows: Bool = false) {
        searchTask?.cancel()
        let key = UUID()
        revision = key
        // The rows stay until the server has answered for as much as they covered.
        let covered = keepingRows ? pages.position.offset : 0
        if !more { refreshesRows = keepingRows }
        if !more, !keepingRows { pages = ChatMessageSearchResults(); globalCount = nil; confirmedBookmarks.removeAll(); bookmarkFailure = nil }
        let nextOffset = keepingRows ? 0 : pages.position.offset
        let selectedFilters = parsed.filters
        loading = true; searched = true; failure = nil
        searchTask = Task {
            defer { if revision == key { loading = false } }
            do {
                let page = try await model.readableMessageSearchPage(query: parsed.keyword, channelID: channelID, offset: nextOffset, hashtag: hashtag, filters:selectedFilters)
                guard revision == key, !Task.isCancelled else { return }
                guard keepingRows else { return applySearchPage(page) }
                var fresh = ChatMessageSearchResults()
                fresh.append(page)
                while fresh.position.hasMore, fresh.position.offset < covered {
                    fresh.append(try await model.readableMessageSearchPage(query: parsed.keyword, channelID: channelID, offset: fresh.position.offset, hashtag: hashtag, filters: selectedFilters))
                    guard revision == key, !Task.isCancelled else { return }
                }
                fresh.removeAll { $0.hasDeletedSource(in: model.deletedPostIDs) }
                pages = fresh; globalCount = nil; confirmedBookmarks.removeAll(); refreshesRows = false
                model.reconcileSearchDocument(owner: previewOwner, results: results)
            } catch {
                guard revision == key, !Task.isCancelled else { return }
                failure = (error as? LocalizedError)?.errorDescription ?? NativeLocalizedStrings.text("Search could not finish. Try again.")
            }
        }
    }
}
