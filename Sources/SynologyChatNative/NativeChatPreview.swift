import Combine
import AppKit
import SwiftUI
import OSLog

struct NativeChatPreviewView: View {
    @StateObject private var model: NativeChatPreviewModel
    init(model: NativeChatPreviewModel, appearancePreferences: NativeAppearancePreferences = .shared, interfaceLanguagePreferences:NativeInterfaceLanguagePreferences? = nil) {
        _model = StateObject(wrappedValue: model)
        _appearancePreferences = ObservedObject(wrappedValue: appearancePreferences)
        _interfaceLanguagePreferences = ObservedObject(wrappedValue:interfaceLanguagePreferences ?? NativeInterfaceLanguagePreferences())
    }
    @ObservedObject private var interfaceLanguagePreferences:NativeInterfaceLanguagePreferences
    @State private var filter = ""
    @State private var searchFocused = false
    /// The result that the arrow keys chose in the search above the conversations.
    @State private var searchChoice: Int64?
    @State private var collapsedSidebar: Set<ChatSidebarGroup> = []
    @State private var showQuickSwitcher = false
    @State private var alertChannelID: Int64?
    @ObservedObject private var appearancePreferences = NativeAppearancePreferences.shared
#if DEBUG
    var fixtureStyle: ChatAppearanceStyle?
    private var effectiveStyle: ChatAppearanceStyle { fixtureStyle ?? appearancePreferences.style(account: model.appearanceSettings?.style) }
#else
    private var effectiveStyle: ChatAppearanceStyle { appearancePreferences.style(account: model.appearanceSettings?.style) }
#endif
    private var wallpaperSettings: ChatAppearanceSettings? { appearancePreferences.followsAccount ? model.appearanceSettings : nil }
    @State private var showDownloads = false
    @State private var showShortcuts = false
    @State private var signInPresentation: NativeSignInPresentation?
    @State private var showSearch = false
    @State private var showHashtags = false
    @State private var showLibrary = false
    @State private var showSavedMessages = false
    @State private var showReminders = false
    @State private var showHiddenConversations = false
    @State private var showBotBrowser = false
    @State private var showChannelBrowser = false
    @State private var showChannelDetails = false
    @State private var promotingChannel: ChatChannel?
    @State private var closingChannel:ChatChannel?
    @State private var showPendingChannelActions = false
    @State private var showNASPicker = false
    @State private var showDrivePicker = false
    @State private var pendingNASSelection:ChatNASSelection?
    @State private var showApplicationLauncher = false
    @State private var showWebhooks = false
    @State private var showPairedDevices = false
    @State private var showProfilePhoto = false
    @State private var showProfileEditor = false
    @State private var showManualPresence = false
    @State private var showThreads = false
    @State private var showConversationThreads = false
    @State private var showPins = false
    @State private var showNewConversation = false
    @State private var showNewChannel = false
    @State private var headerProfileID: Int64?
    @State private var showMembers = false
    /// Opened only after the members window closes, because one sheet cannot replace another.
    @State private var convertsAfterMembers = false
    @State private var stickerPicker: NativeChatPreviewModel.StickerDestination?
    @State private var showMentions = false
    @State private var showPoll = false
    @State private var showSnippet = false
    @State private var snippetRecovery:NativeLongMessageSnippetRecovery?
    @State private var scheduleEntry: ChatScheduleEntry?
    @State private var showScheduledMessages = false
    @State private var timelinePaging = NativeTimelinePaging()
    @State private var editorTarget = NativeComposerText.EditorTarget()
    @State private var composerSelection = NSRange(location: NSNotFound, length: 0)
    @AppStorage("nativeDesktop.showsFormatting") private var showsFormatting = false
    @Environment(\.nativeTitleBarInset) private var titleBarInset
    @State private var hoveredChannel: Int64?
    @State private var showEncryptionUnlock = false
    @State private var showEncryptionManagement = false
    @State private var forgotEncryptionPassword = false
    @State private var attemptedRestore = false
    /// The sign-in window ended the wait for the server, so closing it without signing in must start it again.
    @State private var interruptedWait = false
    @State private var windowActive = false
    @State private var atBottom = false
    @State private var initialScroll = true
    @State private var latestScrollRevision = UUID()
    @State private var composerFocused = false
    @State private var quitting = false
    /// The account the sidebar's search text was typed for.
    @State private var filterScope: String?
    /// The reply box of the open thread has the keyboard, so Command-Return sends the reply.
    @State private var replyFocused = false
    @State private var editedInThread = false
    private var threadIsOpen: Bool { model.threadRoot.map { $0.channel_id == model.selection } == true && model.selectedChannel != nil }

    private var usesNativeVirtualTimeline = NativeChatAppConfiguration.usesNativeMessageViewport
    func usingNativeMessageViewport()->Self {
        var view = self;view.usesNativeVirtualTimeline = true
#if DEBUG
        view.usesNativeTableTimeline = false
#endif
        return view
    }
    #if DEBUG
    private var usesNativeTableTimeline = false
    private var nativeAutomaticComposer = true
    private var nativeTableFixtureEditors:[Int64:NativeMessageEditorFixture] = [:]
    func usingNativeTableTimeline(fixtureEditors:[Int64:NativeMessageEditorFixture] = [:])->Self {
        var view = self;view.usesNativeTableTimeline = true;view.usesNativeVirtualTimeline = false;view.nativeTableFixtureEditors = fixtureEditors;return view
    }
    func usingNativeVirtualTimeline(fixtureEditors:[Int64:NativeMessageEditorFixture] = [:],automaticallySizesComposer:Bool = false)->Self {
        var view = self;view.usesNativeVirtualTimeline = true;view.usesNativeTableTimeline = false;view.nativeTableFixtureEditors = fixtureEditors;view.nativeAutomaticComposer = automaticallySizesComposer;return view
    }
    #endif
    private var automaticallySizesComposer:Bool {
#if DEBUG
        return nativeAutomaticComposer
#else
        return true
#endif
    }
    @ViewBuilder private var conversationTimeline:some View {
        if usesNativeVirtualTimeline {
            nativeConversationTimeline
                .background(NativeConversationWallpaper(model:model,settings:wallpaperSettings,behindMessages:true))
                .overlay {
                    if model.loadingHistory && model.posts.isEmpty && model.error == nil {
                        NativeDelayedProgress(active: true, delay: 0.3, title: "Loading messages…")
                            .foregroundColor(NativeChatColors.muted).padding(16)
                            .background(NativeChatColors.canvas.opacity(0.92),in:RoundedRectangle(cornerRadius:12))
                            .allowsHitTesting(false)
                    }
                }
        } else { legacyConversationTimeline }
    }
    @ViewBuilder private var nativeConversationTimeline:some View {
#if DEBUG
        NativeVirtualTimeline(model:model,onBottomChanged:{ bottom in atBottom = bottom;updateReadVisibility() },paging:timelinePaging,fixtureEditors:nativeTableFixtureEditors)
#else
        NativeVirtualTimeline(model:model,onBottomChanged:{ bottom in atBottom = bottom;updateReadVisibility() },paging:timelinePaging)
#endif
    }
    @ViewBuilder private var legacyConversationTimeline:some View {
#if DEBUG
        if usesNativeTableTimeline {
            NativeTableTimeline(model:model,onBottomChanged:{ bottom in atBottom = bottom;updateReadVisibility() },paging:timelinePaging,fixtureEditors:nativeTableFixtureEditors)
                .background(NativeConversationWallpaper(model:model,settings:wallpaperSettings,behindMessages:true))
                .overlay {
                    if model.loadingHistory && model.posts.isEmpty && model.error == nil {
                        NativeDelayedProgress(active: true, delay: 0.3, title: "Loading messages…")
                            .foregroundColor(NativeChatColors.muted).padding(16)
                            .background(NativeChatColors.canvas.opacity(0.92),in:RoundedRectangle(cornerRadius:12))
                            .allowsHitTesting(false)
                    }
                }
        } else { standardConversationTimeline }
        #else
        standardConversationTimeline
        #endif
    }
    private func timelineNavigation(_ proxy: ScrollViewProxy) -> NativeTimelineViewport.Navigation {
        let account = model.accountGeneration, channel = model.selection, token = model.historyViewportToken
        let revision = model.historyScrollRevision, latest = model.latestHistoryScrollRevision
        let target = model.scrollPostID
        let alignment: NativeTimelineViewport.RowAlignment = model.openedAtUnread ? .newMessages : model.scrollAnchorAtTop ? .top :
            (target != nil && model.posts.last?.id == target ? .latest : .center)
        return .init(revision: revision, target: target, alignment: alignment, isCurrent: {
            model.accountGeneration == account && model.selection == channel && model.historyViewportToken == token &&
                model.historyScrollRevision == revision && model.latestHistoryScrollRevision == latest && !model.loadingHistory
        }, latestRevision: latestScrollRevision, lastPostID: model.pageEndsEarly ? nil : model.posts.last?.id,
           contextEndPostID: model.pageEndsEarly ? model.posts.last?.id : nil, firstPostID: model.posts.first?.id, contains: { id in model.posts.contains { $0.id == id } },
           postCount: model.posts.count, indexOfPost: { id in model.posts.firstIndex { $0.id == id } }, jump: { id, alignment in
            switch alignment {
            case .top, .newMessages: proxy.scrollTo(id, anchor: .top)
            case .latest: proxy.scrollTo(id, anchor: .bottom)
            case .center, .reading: proxy.scrollTo(id, anchor: .center)
            }
        })
    }
    private func scrollInitialConversationIfNeeded(_ proxy: ScrollViewProxy) {
        guard initialScroll, !model.posts.isEmpty, !model.viewingMessageContext, model.scrollPostID == nil else { return }
        // Wait for the row identifiers to mount. The same view can switch
        // conversations or receive an explicit destination before the jump.
        let account = model.accountGeneration, channel = model.selection, token = model.historyViewportToken
        DispatchQueue.main.async {
            guard model.accountGeneration == account, model.selection == channel, model.historyViewportToken == token,
                  !model.posts.isEmpty, !model.viewingMessageContext, model.scrollPostID == nil,
                  initialScroll else { return }
            proxy.scrollTo("timeline-bottom", anchor: .bottom)
            latestScrollRevision = UUID()
            initialScroll = false
        }
    }
    private var standardConversationTimeline:some View {
        let visiblePosts = model.timelinePosts(inThread: false)
        return ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                if model.canLoadOlder {
                                    Button("Load earlier messages") { Task { await model.loadOlder() } }
                                        .disabled(model.loadingHistory).frame(maxWidth: .infinity)
                                }
                                if model.isAtHistoryStart { NativeConversationIntroduction(model: model).padding(.horizontal, 8) }
                                if visiblePosts.isEmpty && !model.pageEndsEarly && !model.loadingHistory && model.error == nil {
                                    NativeEmptyConversationText(model: model).padding(.horizontal, 8)
                                }
                                ForEach(Array(visiblePosts.enumerated()), id: \.element.id) { item in
                                    NativeTimelineRowContent(post:item.element,previous:item.offset > 0 ? visiblePosts[item.offset-1] : nil,model:model)
                                }
                                if model.pageEndsEarly && model.canLoadNewer {
                                    NativeNewerMessagesButton(model: model, reader: model.historyViewportToken)
                                }
                            }
                            .padding(.bottom, 9)
                            .padding(.horizontal,16).padding(.vertical,20).frame(maxWidth: .infinity, alignment: .leading)
                            // The view-ID jump and measured clip must agree on the document end, including its inset.
                            .overlay(alignment: .bottom) {
                                Color.clear.frame(height: 1).id("timeline-bottom").allowsHitTesting(false)
                            }
                                .background(NativeTimelineViewport(token:model.historyViewportToken,paging:timelinePaging,model:model,navigation:timelineNavigation(proxy),bottomChanged: { bottom in
                                    atBottom = bottom
                                    updateReadVisibility()
                                },changed: { [token = model.historyViewportToken,account = model.accountGeneration,channel = model.selection] postID,bottom in
                                    model.noteTimelineViewport(postID:postID,atBottom:bottom,token:token,account:account,channelID:channel)
                                }).allowsHitTesting(false))
                        }.background(NativeConversationWallpaper(model: model, settings: wallpaperSettings, behindMessages: true))
                        .overlay {
                            if model.loadingHistory && model.posts.isEmpty && model.error == nil {
                                NativeDelayedProgress(active: true, delay: 0.3, title: "Loading messages…")
                                    .foregroundColor(NativeChatColors.muted).padding(16)
                                    .background(NativeChatColors.canvas.opacity(0.92),in:RoundedRectangle(cornerRadius:12))
                                    .allowsHitTesting(false)
                            }
                        }
                        .onAppear { scrollInitialConversationIfNeeded(proxy) }
                        .onReceive(model.$posts) { incoming in
                            // Capture the reader position before an incoming row increases the document height.
                            if let last = incoming.last, last.id != model.posts.last?.id, atBottom,
                               last.channel_id == model.selection, !model.loadingHistory,
                               !model.pageEndsEarly {
                                latestScrollRevision = UUID()
                            }
                        }
                        .onChange(of: model.posts.last?.id) { _ in
                            scrollInitialConversationIfNeeded(proxy)
                            updateReadVisibility()
                        }
                        .onChange(of:model.latestHistoryScrollRevision) { revision in
                            let account = model.accountGeneration,channel = model.selection,token = model.historyViewportToken
                            DispatchQueue.main.async {
                                guard model.accountGeneration == account,model.selection == channel,model.historyViewportToken == token,
                                      model.latestHistoryScrollRevision == revision,!model.pageEndsEarly,!model.posts.isEmpty else { return }
                                proxy.scrollTo("timeline-bottom",anchor:.bottom)
                                latestScrollRevision = UUID()
                                initialScroll = false
                            }
                        }
                        .onChange(of: model.editRequest(inThread: false)) { request in
                            if let request { proxy.scrollTo(request.postID, anchor: .center) }
                        }
                        .onChange(of: model.parkedEditScroll(inThread: false)) { request in
                            if request != nil, let id = model.parkedMessageEdit?.postID { proxy.scrollTo(id, anchor: .center) }
                        }
                        .onChange(of: model.historyScrollRevision) { revision in
                            if let id = model.scrollPostID {
                                initialScroll = false
                                let account = model.accountGeneration, channel = model.selection, token = model.historyViewportToken
                                let top = model.scrollAnchorAtTop
                                // Context rows are installed in this same update.
                                // Defer the jump until their identifiers exist.
                                DispatchQueue.main.async {
                                    guard model.accountGeneration == account,model.selection == channel,model.historyViewportToken == token,model.historyScrollRevision == revision,model.scrollPostID == id else { return }
                                    if !top, model.posts.last?.id == id { proxy.scrollTo("timeline-bottom", anchor: .bottom) }
                                    else { proxy.scrollTo(id, anchor: top ? .top : .center) }
                                }
                            }
                        }
                        }
    }

    private var chatLayout: some View {
        GeometryReader { layout in
            let panelWidth = min(390, max(300, layout.size.width * 0.3))
            let hasThread = threadIsOpen
            let hasPanel = showLibrary && !hasThread && model.selectedChannel != nil
            let hideSidebar = hasThread ? layout.size.width < Panel.windowWidthWithSidebar : hasPanel && layout.size.width < 1100
            let compactHeader = layout.size.width - (hasThread ? Panel.usualWidth : 0) < 1040 || hasPanel
            let maximumSidebar = hasPanel || layout.size.width < 980 ? 250.0 : 320
            NativeChatWindowLayout(hidesSidebar: hideSidebar, maximumSidebar: hasThread ? min(maximumSidebar, Panel.maximumSidebar(window: layout.size.width)) : maximumSidebar) {
                conversationSidebar()
            } page: {
                HStack(spacing: 0) {
                    conversationPane(compactHeader: compactHeader, height: layout.size.height, minimumWidth: hasThread ? Panel.conversationWidth : 480)
                    if hasThread {
                        Rectangle().fill(NativeChatColors.separator).frame(width: 1)
                        NativeThreadPanel { conversationThread }
                    } else if showLibrary, let channel = model.selectedChannel {
                        Rectangle().fill(NativeChatColors.separator).frame(width: 1)
                        NativeConversationLibrary(model: model, channelID: channel.id) {
                            showLibrary = false
                            focusComposer()
                        }
                        .id(channel.id)
                        .frame(width: panelWidth)
                    }
                }
            }
        }
        .foregroundColor(NativeChatColors.text)
        .tint(NativeChatColors.accent)
    }

    private typealias Panel = NativeThreadPanel<EmptyView>
    private func conversationPane(compactHeader: Bool, height: CGFloat, minimumWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            conversationHeader(compact: compactHeader)
            Rectangle().fill(NativeChatColors.separator).frame(height: 1)
            if model.viewingMessageContext {
                HStack {
                    Text(model.messageContextUnavailable ? "Message no longer available" : "Showing message context").font(.caption).foregroundColor(NativeChatColors.muted)
                    if model.canRetryMessageContext {
                        Button("Retry opening message") { [reader = model.historyViewportToken] in
                            model.retryMessageContext(reader: reader)
                        }.font(.caption)
                    }
                    Spacer()
                    NativeLatestMessagesButton(model: model)
                }.padding(.horizontal, 20).padding(.vertical, 10)
                Divider()
            }
            if let error = model.error {
                Text(error).font(.callout).foregroundColor(NativeChatColors.warning).padding(16).textSelection(.enabled)
                Divider()
            }
            if let edit = model.recoveredThreadEdit {
                NativeRecoveredThreadEditView(model: model, edit: edit).id(edit.id)
                Divider()
            }
            NativeSessionNotices(model: model, signIn: showSignIn)
            NativeNotificationLookupStatus(model:model)
            if let notice = model.draftRecoveryNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundColor(NativeChatColors.warning).padding(16)
                    .accessibilityLabel(notice)
                Divider()
            }
            if model.selection == nil {
                VStack(spacing: 12) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 30)).foregroundColor(NativeChatColors.muted)
                    Text(model.connected ? "Choose a conversation" : model.waitingForServer ? "Waiting for your server…" : "Your conversations").font(.title3.weight(.medium))
                    Text(model.connected ? "Read recent messages or load earlier history." : model.waitingForServer ? "You will be signed in when it can be reached." : "Sign in to connect directly to your server.")
                        .foregroundColor(NativeChatColors.muted)
                    if let reason = model.waitingReason {
                        Text(verbatim: reason).font(.callout).foregroundColor(NativeChatColors.muted)
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                conversationTimeline
                    .overlay(alignment: .top) {
                        VStack(spacing: 0) {
                            NativeParkedMessageEditNotice(model: model, inThread: false)
                            NativeScrollingDateLabel(date: timelinePaging.date, model: model)
                        }
                    }
                    .overlay(alignment:.bottom) {
                        // The message context bar above the timeline has the same button.
                        if !atBottom || model.pageEndsEarly || model.refreshFailed, !model.loadingHistory || model.pagingHistory, !model.posts.isEmpty, !model.viewingMessageContext {
                            NativeLatestMessagesButton(model: model)
                                .shadow(color:.black.opacity(0.18),radius:5,y:2)
                                .padding(.bottom,12)
                        }
                    }
            }
            NativeSlashReplies(model: model)
            NativeSendingMessages(model: model)
            NativeUploadQueueView(model: model, channelID: model.selection)
            if let channel = model.selectedChannel, model.canRead(channel.id), let readOnly = model.readOnlyConversation(channel) {
                NativeReadOnlyNotice(conversation: readOnly, draft: model.draft, names: model.mentionNames,
                                     showScheduledMessages: model.canManageSchedules(channelID: channel.id) ? { showScheduledMessages = true } : nil)
                    .padding(.horizontal, 24).padding(.vertical, 16)
            } else if let channel = model.selectedChannel, model.canRead(channel.id) {
                VStack(alignment: .leading, spacing: 0) {
                    if showsFormatting {
                        NativeFormattingToolbar(text: model.draft, selection: composerSelection, editorTarget: editorTarget, focused: $composerFocused)
                            .disabled(model.isEditingMessage || model.sending).padding(.horizontal, 7).padding(.top, 6)
                    }
                    HStack(alignment: .bottom, spacing: 4) {
                        composerAddMenu(channel)
                        ZStack(alignment: .topLeading) {
                            if model.draft.isEmpty {
                                Text(NativeLocalizedStrings.object("Message %@",model.title(channel))).font(.system(size: NativeChatMetrics.reading)).lineLimit(1)
                                    .foregroundColor(NativeChatColors.muted).padding(.leading, 9).padding(.top, 5)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                            NativeAutocompleteComposer(model: model, channelID: channel.id, text: Binding(get: { model.draft }, set: { model.draft = $0 }), selection: $composerSelection, focused: Binding(get: { composerFocused && !model.movedByApp }, set: { if $0 { model.movedByApp = false }; composerFocused = $0 }), label: NativeLocalizedStrings.object("Message to %@",model.title(channel)),minimumHeight:NativeAutocompleteComposer.messageMinimum,maximumHeight:automaticallySizesComposer && !model.isEditingMessage ? NativeAutocompleteComposer.maximumHeight(inWindowOf:height,minimum:NativeAutocompleteComposer.messageMinimum) : NativeAutocompleteComposer.messageMinimum,automaticallySizes:automaticallySizesComposer,onSubmit:{ model.submitMessage() },editorTarget:editorTarget,paging:timelinePaging,onAttachmentInput:{ model.receiveComposerAttachment($0) })
                                .id(channel.id).disabled(model.isEditingMessage)
                                .font(.system(size: NativeChatMetrics.reading)).scrollContentBackground(.hidden)
                                .padding(.top, 1)
                                .accessibilityLabel(NativeLocalizedStrings.object("Message to %@",model.title(channel)))
                        }
                        Button { showsFormatting.toggle() } label: { Image(systemName: "textformat") }
                            .buttonStyle(NativeToolbarButtonStyle(selected: showsFormatting))
                            .accessibilityLabel("Formatting").accessibilityAddTraits(showsFormatting ? .isSelected : [])
                            .help(showsFormatting ? "Hide formatting" : "Show formatting")
                        Button { stickerPicker = model.stickerDestination(inThread: false) } label: { Image(systemName: "face.smiling") }
                            .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Emoji and stickers")
                            .disabled(!model.canInteract || model.sending || model.isEditingMessage)
                            .popover(item: $stickerPicker) { destination in
                                NativeComposerEmojiPicker(preferences: model.emojiPreferences, chooseEmoji: { kind in
                                    guard stickerPicker == destination, model.stickerDestination(inThread: false) == destination,
                                          editorTarget.insert(kind, into: model.draft) else { return }
                                    model.emojiPreferences.record(kind)
                                }, chooseSticker: { name in
                                    guard stickerPicker == destination else { return }
                                    stickerPicker = nil
                                    Task { await model.sendSticker(name, to: destination) }
                                }, assets: model.stickers)
                            }
                            // The picker keeps the keyboard while it is open, so that several emoji can be chosen.
                            .onChange(of: stickerPicker) { if model.canInteract, !model.isEditingMessage { editorTarget.followPicker(open: $0 != nil, $composerFocused) } }
                        Button { showMentions = true } label: { Image(systemName: "at") }
                            .buttonStyle(NativeToolbarButtonStyle()).accessibilityLabel("Mention someone")
                            .disabled(!model.canInteract || model.sending || model.isEditingMessage)
                            .popover(isPresented: $showMentions) {
                                NativeMentionPicker(model: model, channelID: channel.id, restoreFocus: { composerFocused = true }) { mention in
                                    let edit = ChatComposerEdit.insert(mention, into: model.draft, selection: composerSelection, separated: true)
                                    model.draft = edit.text; composerSelection = edit.selection
                                    showMentions = false; composerFocused = true
                                }
                            }
                        Button { guard NativeComposerText.allowsComposerAction else { return };model.submitMessage() } label: {
                            Image(systemName: "arrow.up")
                        }.accessibilityLabel(model.sending && !model.canSend ? "Sending…" : "Send").help("Send")
                            .buttonStyle(NativeComposerSendStyle()).disabled(!model.canSend)
                            .contextMenu { scheduleItems }
                            .padding(.leading, 4)
                    }.padding(7)
                    NativeUploadStatusView(model: model).padding(.horizontal, 12)
                    NativeMessageLengthNotice(text: model.draft,convertToSnippet:model.prepareLongMessageSnippet() == nil ? nil : { snippetRecovery = model.prepareLongMessageSnippet() }).padding(.horizontal, 12)
                    if model.needsDeliveryCheck {
                        Text("Draft kept · Check recent messages").font(.system(size: NativeChatMetrics.detail)).foregroundColor(NativeChatColors.muted)
                            .padding(.horizontal, 12).padding(.bottom, 8)
                    }
                }.background(NativeChatColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: NativeChatMetrics.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: NativeChatMetrics.cardRadius).stroke(composerFocused ? NativeChatColors.muted.opacity(0.6) : NativeChatColors.separator, lineWidth: 1))
                    .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 24)
                    .overlay(alignment: .bottom) {
                        HStack(spacing: 8) {
                            NativeTypingIndicator(presence: model.typing, channelID: channel.id, ownerID: model.userID, names: model.names)
                            Spacer(minLength: 0)
                            if composerFocused, !model.draft.isEmpty {
                                NativeReturnKeyHint(action: .send).font(.system(size: 11)).foregroundColor(NativeChatColors.muted)
                            }
                        }.frame(height: 24).padding(.horizontal, 32)
                    }
                    .onChange(of: model.draft) { _ in model.composerEdited(focused: composerFocused) }
                    // Losing the keyboard also shows that this box had it after the thread ended.
                    .onChange(of: composerFocused) { model.threadEndedByItself = false; if $0 { model.movedByApp = false } else { model.composerLostFocus() } }
            } else {
                if let channel = model.selectedChannel, model.hasUnusableKey(channel) {
                    NativeUnusableChannelKeyNotice(model: model, channel: channel) { closingChannel = channel }.padding(16)
                } else if model.selectedChannel?.encrypted == true {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(model.hasEncryptionKeyPair ? "Unlock to read and send encrypted messages." : !model.offersEncryptionSetup ? "Encryption is turned off for this account, so it can’t open encrypted conversations." : "Set up encryption for this account to access encrypted conversations.")
                            .font(.callout).foregroundColor(NativeChatColors.muted)
                        if model.hasEncryptionKeyPair { Button("Unlock encrypted conversations") { showEncryptionUnlock = true }.buttonStyle(NativeSendButtonStyle()) }
                        else if model.offersEncryptionSetup { Button("Set up encryption…") { showEncryptionManagement = true }.buttonStyle(NativeSendButtonStyle()).disabled(!model.connected || model.sending) }
                    }.padding(16)
                } else {
                    Text(NativeChatAppConfiguration.developmentUI ? "Native preview" : "").font(.caption).foregroundColor(NativeChatColors.muted).padding(16)
                }
            }
        }.frame(minWidth: minimumWidth, maxWidth: .infinity, maxHeight: .infinity).background(NativeChatColors.canvas)
            .nativeConversationFileDrop(model:model)
            // A message box that is gone cannot keep Escape from closing the thread beside it.
            .onChange(of: model.selectedConversationIsWritable) { if !$0 { composerFocused = false } }
            .onChange(of: model.error) { if let error = $0 { NativeAnnouncement.post(error) } }
    }

    /// Everything that can be added to a message, so the message box itself stays one line.
    private func composerAddMenu(_ channel: ChatChannel) -> some View {
        Menu {
            Group {
                Button("From this Mac…") {Task {await model.chooseAttachment()}}
                Button("Capture screenshot…") {model.captureScreenshot(inThread:false)}.disabled(model.preparingComposerAttachment || model.attachmentBatch != nil)
                Button("Capture without this window…") {model.captureScreenshot(inThread:false,capture:NativeScreenshotCapture.captureHidingApp)}.disabled(model.preparingComposerAttachment || model.attachmentBatch != nil)
                Button("From NAS…") {showNASPicker = true}.disabled(!model.canChooseNASFiles())
                Button("From Synology Drive…") {showDrivePicker = true}.disabled(!model.canChooseDriveFiles())
            }.disabled(!model.canInteract || model.sending || model.isEditingMessage || !ChatMessageText.isAllowed(model.draft))
            Divider()
            Button("Create a poll") { showPoll = true }.disabled(!model.canCreatePoll)
            Button("Create a snippet") { snippetRecovery = nil;showSnippet = true }.disabled(!model.canCreateSnippet())
            Button("Commands") { Task { do { try await model.prepareSlashCommands() } catch is CancellationError { } catch { model.error = error.localizedDescription } } }
                .disabled(!model.canOpenSlashCommands())
            Divider()
            scheduleItems
        } label: { Image(systemName: "plus").font(.system(size: 14, weight: .medium)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(NativeChatColors.muted)
            .frame(width: 30, height: 30)
            .accessibilityLabel("Add to message").help("Add a file, poll, snippet or scheduled message")
    }
    @ViewBuilder private var scheduleItems: some View {
        Button("Schedule a message") { scheduleEntry = model.draft.isEmpty ? .independent : .messageDraft }.disabled(!model.canCreateSchedule)
        Button("Scheduled messages…") { showScheduledMessages = true }.disabled(model.selection.map { !model.canManageSchedules(channelID:$0) } ?? true)
    }

    private func conversationSidebar() -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: max(12, titleBarInset + 8)).allowsHitTesting(false)
            if model.connected {
                HStack(spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").font(.system(size: 12))
                        NativeSidebarSearchField(text: $filter, focused: $searchFocused, move: moveSearchChoice, submit: openSearchChoice, cancel: leaveSearch)
                    }.foregroundColor(NativeChatColors.muted).padding(.horizontal, 9).frame(height: 30)
                        .background(NativeChatColors.sidebarHover, in: RoundedRectangle(cornerRadius: NativeChatMetrics.controlRadius))
                        .padding(.trailing, 4)
                    Button { showNewConversation = true } label: { Image(systemName: "square.and.pencil") }
                        .help("New conversation").accessibilityLabel("New conversation")
                        .disabled(!model.canPerform(.newConversation))
                    if model.canCreateNamedChannel {
                        Button { showNewChannel = true } label: { Image(systemName: "plus") }
                            .help("New channel").accessibilityLabel("New channel")
                            .disabled(!model.canPerform(.newChannel))
                    }
                }.buttonStyle(NativeToolbarButtonStyle()).padding(.horizontal, 8).padding(.bottom, 8)
                VStack(spacing: 0) {
                    Button { showThreads = true } label: { NativeSidebarItem(title: "Threads", symbol: "text.bubble") }
                        .accessibilityLabel("Threads collection")
                    Button { showSavedMessages = true } label: { NativeSidebarItem(title: "Saved messages", symbol: "bookmark") }
                        .accessibilityLabel("Saved messages")
                    Button { showReminders = true } label: { NativeSidebarItem(title: "Reminders", symbol: "bell") }
                        .accessibilityLabel("Reminders")
                    Menu {
                        Button("Quick switcher…") { toggleQuickSwitcher() }.disabled(!model.canPresentQuickSwitcher)
                        Divider()
                        Button("Browse channels…") { showChannelBrowser = true }
                        Button("Browse bots…") { showBotBrowser = true }
                        Button("Archive history…") { model.showArchives() }.disabled(!model.connected)
                        Button("Hidden conversations…") { showHiddenConversations = true }
                    } label: {
                        NativeSidebarItem(title: "More", symbol: "ellipsis.circle", opensMenu: true).accessibilityElement(children: .ignore)
                    }.menuStyle(.button).menuIndicator(.hidden)
                        .accessibilityLabel("More: quick switcher, channels, bots, archive history and hidden conversations")
                        .help("Conversation tools · Quick switcher: ⌘K")
                }.buttonStyle(.plain).padding(.horizontal, 8).padding(.bottom, 4)
                if model.hasPendingActions {
                    Button { showPendingChannelActions = true } label: {
                        Label("Pending actions",systemImage:"exclamationmark.circle").font(.system(size: NativeChatMetrics.interface, weight: .medium)).foregroundColor(NativeChatColors.warning).padding(.horizontal,18).padding(.vertical,8)
                    }.buttonStyle(.plain)
                }
                let sections = model.sidebarSections(query: filter)
                let highlighted = filter.isEmpty || !searchFocused ? nil : NativeSidebarSearch.highlighted(searchChoice, in: sections.flatMap(\.channels).map(\.id))
                ScrollViewReader { sidebarScroll in
                List(selection: Binding(get:{ model.selection },set:{ if $0 != model.selection { model.selectConversation($0) } })) {
                    ForEach(sections) { section in
                        let group = sidebarGroupTitle(section.group)
                        let items = section.channels
                        if !items.isEmpty {
                            Section {
                                if !collapsedSidebar.contains(section.group) || !filter.isEmpty {
                                ForEach(items) { channel in
                                    HStack(spacing: 9) {
                                        if ["public", "private"].contains(channel.type) {
                                            Image(systemName: channel.channelSymbol)
                                                .font(.system(size: 13)).foregroundColor(NativeChatColors.muted).frame(width: 20)
                                        } else if channel.type == "chatbot" {
                                            Image(systemName: "sparkles").font(.system(size: 13)).foregroundColor(NativeChatColors.muted).frame(width: 20)
                                        } else { NativeUserAvatar(avatars:model.avatars,user:model.sidebarUser(channel),name:model.title(channel),size:20,presence:model.directPresence(channel)).modifier(NativeEncryptedBadge(encrypted:channel.encrypted,avatarSize:20)) }
                                        let unread = channel.sidebarUnreadCount > 0, selected = model.selection == channel.id
                                        Text(model.title(channel)).font(.system(size: NativeChatMetrics.interface, weight: unread ? .semibold : .medium)).italic(model.deactivatedPeer(channel) != nil).lineLimit(1)
                                            .foregroundColor(unread || selected ? NativeChatColors.text : NativeChatColors.muted)
                                        Spacer(minLength: 0)
                                        if model.hasUnsentDraft(channel) { Image(systemName: "pencil").font(.system(size: 11)).foregroundColor(NativeChatColors.muted).help("Unsent draft") }
                                        if channel.badgeUnreadCount > 0 { NativeSidebarCount(count: channel.badgeUnreadCount) }
                                    }.padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle()).tag(channel.id)
                                    .onHover { inside in if inside { hoveredChannel = channel.id } else if hoveredChannel == channel.id { hoveredChannel = nil } }
                                    .contextMenu {
                                        if channel.sidebarUnreadCount > 0 { Button("Mark as read") { Task { await model.markRead([channel.id]) } }.disabled(!model.canInteract) }
                                        Button("Conversation notifications…") { alertChannelID = channel.id }.disabled(!model.canEditChannelAlerts || model.channelAlertsBusy)
                                        Divider()
                                        Button(channel.is_star == true ? "Remove from starred" : "Star conversation") { Task { await model.performConversationOrganization(channel,change:.star(channel.is_star != true)) } }
                                            .disabled(!model.canOrganizeConversation(channel,change:.star(channel.is_star != true)))
                                        if channel.supportsClosing && (model.channelPermissions?.allows("channel_close") == true || model.pendingChannelClosures[channel.id] != nil) {
                                            Button(model.pendingChannelClosures[channel.id] == nil ? (channel.type == "anonymous" ? "Close conversation…" : "Close channel…") : "Check close status…") { closingChannel = channel }
                                                .disabled(model.channelManagementBusy)
                                        }
                                        if channel.type != "synobot" {
                                            Button("Hide conversation") { Task { await model.performConversationOrganization(channel,change:.hide) } }
                                                .disabled(!model.canOrganizeConversation(channel,change:.hide))
                                        }
                                    }

                                        .listRowSeparator(.hidden).listSectionSeparator(.hidden)
                                        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                                        .listRowBackground(NativeSidebarRowBackground(selected: model.selection == channel.id, hovered: hoveredChannel == channel.id || highlighted == channel.id))
                                        .accessibilityElement(children: .ignore)
                                        .accessibilityLabel(NativeLocalizedStrings.objects("%@, %@",model.sidebarLabel(channel),channel.sidebarUnreadDescription))
                                        .accessibilityValue(model.hasUnsentDraft(channel) ? NativeLocalizedStrings.text("Unsent draft") : "")
                                        .accessibilityHint("Open conversation")
                                }
                                }
                            } header: {
                                let hidden = collapsedSidebar.contains(section.group) && filter.isEmpty ? section.badgeUnreadCount : 0
                                Button {
                                    if collapsedSidebar.contains(section.group) { collapsedSidebar.remove(section.group) } else { collapsedSidebar.insert(section.group) }
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(group)
                                        Image(systemName: collapsedSidebar.contains(section.group) && filter.isEmpty ? "chevron.right" : "chevron.down").font(.system(size: 8, weight: .bold))
                                        Spacer(minLength: 0)
                                        if hidden > 0 { NativeSidebarCount(count: hidden) }
                                    }.font(.system(size: NativeChatMetrics.detail, weight: .medium)).foregroundColor(NativeChatColors.muted)
                                        .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 4).contentShape(Rectangle())
                                }.buttonStyle(.plain).disabled(!filter.isEmpty)
                                    .accessibilityLabel(NativeLocalizedStrings.object(filter.isEmpty ? (collapsedSidebar.contains(section.group) ? "Expand %@" : "Collapse %@") : "%@ search results",group))
                                    .accessibilityValue(hidden > 0 ? NativeLocalizedStrings.count("%lld unread",Int64(hidden)) : "")
                            }
                        }
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden)
                    .task(id: hoveredChannel) {
                        guard let channel = hoveredChannel, (try? await Task.sleep(nanoseconds: 60_000_000)) != nil else { return }
                        await model.prepareConversation(channel)
                    }
                    .overlay(NativeSidebarUnreadHints(rows: NativeSidebarUnread.rows(sections, collapsed: filter.isEmpty ? collapsedSidebar : []),
                                                      chooseOpenRow: { if !model.isEditingMessage { model.selectConversation(model.selection) } }) { collapsedSidebar.remove($0) })
                    .onChange(of: searchChoice) { if let id = $0 { sidebarScroll.scrollTo(id) } }
                    .onChange(of: filter) { _ in
                        searchChoice = nil
                        guard searchFocused, !filter.isEmpty else { return }
                        let first = model.sidebarSections(query: filter).lazy.flatMap(\.channels).first
                        NativeAnnouncement.post(first.map(model.sidebarLabel) ?? NativeLocalizedStrings.text("No matching destinations"), afterTyping: true)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NativeChatAppConfiguration.productName).font(.system(size: NativeChatMetrics.title, weight: .semibold))
                    Text(NativeChatAppConfiguration.developmentUI ? "Native client · Preview" : "Your team, connected").font(.system(size: NativeChatMetrics.detail)).foregroundColor(NativeChatColors.muted)
                }.padding(.horizontal, 16).padding(.top, 8)
                Spacer()
            }
            NativeChatColors.sidebarSelected.frame(height: 1)
            VStack(alignment: .leading, spacing: 10) {
                if model.connected {
                    HStack(spacing: 10) {
                        NativeUserIdentity(model:model,userID:model.userID ?? 0,size:28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.directory.first(where: { $0.user_id == model.userID }).map { model.displayName($0) } ?? NativeLocalizedStrings.text("Your account"))
                                .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            HStack(spacing: 5) {
                                Circle().fill(model.liveStatus == .live ? NativeChatColors.success : NativeChatColors.warning).frame(width: 5, height: 5)
                                Text(footerStatus)
                                    .font(.system(size: 11)).foregroundColor(NativeChatColors.muted).lineLimit(1)
                                    .help(model.liveStatus.title).accessibilityLabel(model.liveStatus.title)
                                    .accessibilityValue(model.liveStatus == .live ? Text(model.manualPresenceStatus) : Text(verbatim: ""))
                            }
                        }
                        Spacer(minLength: 0)
                        NativeSnoozeMenu(model: model, snooze: model.snooze) { model.openSettings(.notifications) }
                        Menu {
                        NativeManualPresenceMenuItems(model: model) { showManualPresence = true }
                        Button("Edit profile…") { showProfileEditor = true }
                        Button("Profile photo…") { showProfilePhoto = true }
                        Divider()
                        Button("Settings…") { model.showDesktopSettings = true }
                        Button("Paired devices…") { showPairedDevices = true }
                        if model.showsEncryptionSettings { Button("Encryption settings…") { showEncryptionManagement = true }.disabled(model.sending) }
                        if model.hasEncryptionKeyPair {
                            Button(model.encryptionUnlocked ? "Lock encrypted conversations" : "Unlock encrypted conversations") {
                                toggleEncryptionLock()
                            }.disabled(model.sending)
                        }
                        Divider()
                        Button("Downloads…") { showDownloads = true }
                        Button("Synology apps…") { showApplicationLauncher = true }
                        Button("Integrations…") { showWebhooks = true }
                        Divider()
                        if model.notificationsBlocked { Button("macOS is blocking notifications…") { NativeNotificationPermission.openSystemSettings() } }
                        if model.notificationsEnabled && NativeChatAppConfiguration.developmentUI {
                            Button("Test notification") { model.testNotification() }
                        }
                        if model.liveStatus != .live { Button("Reconnect") { Task { await model.reconnect() } }.disabled(model.connecting || model.sending) }
                        Divider()
                        if model.canRevokeSession {
                            Button("Sign out") { Task { await NativeSignOutPrompt.signOut(model: model) } }.disabled(model.sending || model.connecting)
                        } else {
                            Button("Disconnect") { Task { await NativeSignOutPrompt.signOut(model: model) } }.disabled(model.sending || model.connecting)
                        }
                        } label: {
                            Label("Account and connection settings", systemImage: "ellipsis")
                                .labelStyle(.iconOnly).frame(width: 24, height: 28)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help(model.accountDisplay)
                    }
                } else {
                    Button(model.waitingForServer ? "Sign in to Synology Chat" : model.restoringSavedSession ? "Restoring sign-in…" : model.connecting ? "Connecting…" : "Sign in to Synology Chat") {
                        interruptedWait = model.stopWaitingForServer(); showSignIn()
                    }
                        .buttonStyle(NativeSendButtonStyle()).disabled(!model.waitingForServer && (model.connecting || model.restoringSavedSession))
                    if NativeChatAppConfiguration.allowsOfficialSessionImport {
                        Button("Use official app session") { Task { await model.connect() } }
                            .font(.caption).disabled(model.connecting || model.restoringSavedSession)
                    }
                }
                if !model.connected {
                    Text(model.waitingForServer ? NativeLocalizedStrings.text("Waiting for your server…") :
                        (NativeChatAppConfiguration.allowsOfficialSessionImport ? "Sign in directly, or use your current official app session while testing." : "Sign in to load your conversations."))
                        .font(.system(size: NativeChatMetrics.detail)).foregroundColor(NativeChatColors.muted).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(.horizontal, model.connected ? 14 : 16).padding(.vertical, 12)
        }
    }

    private func conversationHeader(compact: Bool) -> some View {
        let peer = model.directConversationTitleUser
        let title = peer.map(model.nameFormat.fullDisplay) ?? model.selectedChannel.map(model.headerTitle) ?? NativeLocalizedStrings.text("Conversations")
        let actionLabel: String
        if peer != nil {
            let presence = model.selectedChannel.flatMap(model.directPresence)
            actionLabel = NativeLocalizedStrings.object("View profile for %@", title) + (presence.map { ", " + $0.label } ?? "")
        } else if let channel = model.selectedChannel {
            let key = ["public", "private"].contains(channel.type) ? "Channel details for %@" : "Conversation members for %@"
            actionLabel = NativeLocalizedStrings.object(key, title)
        } else {
            actionLabel = title
        }
        let groupUsers = model.groupConversationTitleUsers
        return HStack(spacing: 10) {
            if let channel = model.selectedChannel, !groupUsers.isEmpty {
                NativeGroupConversationTitle(model: model, channel: channel, members: groupUsers, subtitle: conversationSubtitle)
                    .id(channel.id).layoutPriority(1)
            } else {
                conversationTitleButton(peer: peer, title: title, actionLabel: actionLabel)
            }
            Spacer(minLength: 0)
            // The foot of the sidebar shows that everything is fine. This is only for when it is not.
            if model.connected, model.liveStatus != .live {
                HStack(spacing: 5) {
                    Circle().fill(NativeChatColors.warning).frame(width: 6, height: 6)
                    Text(connectionStatusLabel).font(.system(size: NativeChatMetrics.detail)).foregroundColor(model.liveStatus == .rejected ? NativeChatColors.warning : NativeChatColors.muted)
                }.fixedSize().help(model.liveStatus.title).accessibilityElement(children: .ignore).accessibilityLabel(model.liveStatus.title)
            }
            NativeDelayedProgress(active: model.loadingHistory || model.connecting || model.preparingComposerAttachment)
            NativeUnreadThreadsButton(model: model, compact: compact) { showConversationThreads = true }
            HStack(spacing: 3) {
                NativeMembersButton(model: model, access: model.memberAccess) { showMembers = true }
                if !compact {
                    Button { showPins = true } label: { Image(systemName: "pin") }
                        .help("Pinned messages").accessibilityLabel("Pinned messages").disabled(model.selection.map { !model.canBrowsePinsAndFiles($0) } ?? true)
                    Button { showLibrary = true } label: { Image(systemName: "square.stack.3d.up") }
                        .help(model.isEncryptedConversation(model.selection) ? "Files" : "Files and links").accessibilityLabel(model.isEncryptedConversation(model.selection) ? "Files" : "Files and links").disabled(model.selection.map { !model.canBrowsePinsAndFiles($0) } ?? true)
                }
                Button { guard !model.isEditingMessage else { return };showSearch = true } label: { Image(systemName: "magnifyingglass") }
                    .help("Search messages (⌘F)").accessibilityLabel("Search messages").disabled(!model.canPerform(.search))
                Menu {
                    if compact {
                        Button("Pinned messages") { showPins = true }.disabled(model.selection.map { !model.canBrowsePinsAndFiles($0) } ?? true)
                        Button(model.isEncryptedConversation(model.selection) ? "Files" : "Files and links") { showLibrary = true }.disabled(model.selection.map { !model.canBrowsePinsAndFiles($0) } ?? true)
                    }
                    Button("Browse hashtags") { showHashtags = true }.disabled(model.selection.map { !model.canBrowseHashtags($0) } ?? true)
                    Button("Refresh messages") { model.refreshMessages() }.disabled(!model.canRefreshMessages)
                    if let channel = model.selectedChannel {
                        Divider()
                        Button(channel.is_star == true ? "Remove from starred" : "Star conversation") { Task { await model.performConversationOrganization(channel, change: .star(channel.is_star != true)) } }
                            .disabled(!model.canOrganizeConversation(channel, change: .star(channel.is_star != true)))
                        Button("Conversation notifications…") { alertChannelID = channel.id }.disabled(!model.canEditChannelAlerts || model.channelAlertsBusy)
                        if model.pendingPromotions[channel.id] != nil || model.promotionRecoveryError != nil { Button("Check conversion status…") { promotingChannel = channel }.disabled(model.channelManagementBusy) }
                        else if channel.type == "anonymous" { Button("Convert to private channel…") { promotingChannel = channel }.disabled(!model.canPromoteConversation(channel)) }
                        if ["public", "private"].contains(channel.type) { Button("Channel details…") { showChannelDetails = true } }
                        if channel.supportsClosing && (model.channelPermissions?.allows("channel_close") == true || model.pendingChannelClosures[channel.id] != nil) {
                            Button(model.pendingChannelClosures[channel.id] == nil ? (channel.type == "anonymous" ? "Close conversation…" : "Close channel…") : "Check close status…") { closingChannel = channel }.disabled(model.channelManagementBusy)
                        }
                        if channel.type != "synobot" {
                            Button("Hide conversation") { Task { await model.performConversationOrganization(channel, change: .hide) } }.disabled(!model.canOrganizeConversation(channel, change: .hide))
                        }
                        Divider()
                        Button("Refresh conversation list") { Task { do { try await model.refreshConversationOrganization() } catch is CancellationError { } catch { model.error = "Could not refresh the conversation list." } } }.disabled(model.conversationOrganizationBusy)
                    }
                } label: {
                    Label("Conversation actions", systemImage: "ellipsis").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 30, height: 30).tint(NativeChatColors.muted)
                .help("Conversation actions")
            }.buttonStyle(NativeToolbarButtonStyle()).fixedSize()
        }.padding(.leading, 20).padding(.trailing, 12).frame(height: 56).background { NativeWindowDragArea() }
    }
    private func conversationTitleButton(peer: ChatUser?, title: String, actionLabel: String) -> some View {
        Button {
            if let current = model.directConversationTitleUser, current.user_id == peer?.user_id { headerProfileID = current.user_id }
            else if let channel = model.selectedChannel, ["public", "private"].contains(channel.type) { showChannelDetails = true }
            else { showMembers = true }
        } label: {
            HStack(spacing: 10) {
                if let channel = model.selectedChannel, let presence = model.directPresence(channel) {
                    NativeUserAvatar(avatars: model.avatars, user: model.sidebarUser(channel), name: model.title(channel), size: 28, presence: presence)
                } else if let channel = model.selectedChannel {
                    Image(systemName: channel.encrypted ? "lock.shield" : channel.type == "private" ? "lock" : channel.type == "public" ? "number" : "bubble.left.and.bubble.right")
                        .font(.system(size: 15, weight: .medium)).frame(width: 20).foregroundColor(NativeChatColors.muted)
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(verbatim: title)
                            .italic(model.selectedChannel.map { model.deactivatedPeer($0) != nil } == true)
                            .font(.system(size: NativeChatMetrics.title, weight: .semibold)).lineLimit(1).foregroundColor(NativeChatColors.text)
                        if model.selectedChannel?.is_star == true {
                            Image(systemName: "star.fill").font(.system(size: 11)).foregroundColor(NativeChatColors.unread).accessibilityLabel("Starred")
                        }
                        if model.selectedChannel != nil { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundColor(NativeChatColors.muted) }
                    }
                    NativeHeaderSubtitle(text: conversationSubtitle)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).layoutPriority(1)
            .disabled(model.selectedChannel == nil || !model.connected)
            .help(actionLabel + "\n" + conversationSubtitle)
            .accessibilityLabel(actionLabel)
            .modifier(NativeHeaderPurposeLinks(text: conversationSubtitle))
            .modifier(NativeUserProfilePresentation(model: model, userID: headerProfileID ?? 0,
                showing: Binding(get: { headerProfileID != nil && peer?.user_id == headerProfileID },
                                 set: { if !$0 { headerProfileID = nil } })))
            .onChange(of: peer?.user_id) { _ in headerProfileID = nil }
            .onChange(of: model.accountGeneration) { _ in headerProfileID = nil }
    }

    private func sidebarGroupTitle(_ group:ChatSidebarGroup)->String {
        switch group {
        case .unread: return NativeLocalizedStrings.text("Unread")
        case .starred: return NativeLocalizedStrings.text("Starred")
        case .channels: return NativeLocalizedStrings.text("Channels")
        case .conversations: return NativeLocalizedStrings.text("Conversations")
        case .bots: return NativeLocalizedStrings.text("Bots")
        }
    }
    private var conversationSubtitle: String {
        guard let channel = model.selectedChannel else { return NativeLocalizedStrings.text("Your team conversations") }
        return model.conversationDescription(channel)
    }
    private var connectionStatusLabel: String {
        switch model.liveStatus {
        case .connecting: return NativeLocalizedStrings.text("Connecting")
        case .live: return NativeLocalizedStrings.text("Live")
        case .reconnecting: return NativeLocalizedStrings.text("Reconnecting")
        case .offline: return NativeLocalizedStrings.text("Offline")
        case .rejected: return NativeLocalizedStrings.text("Reconnect needed")
        }
    }

    private var observedChat: some View {
        chatLayout
        .onChange(of:model.hiddenConversationRoute) { _ in showHiddenConversations = false;filter = "" }
        .onChange(of:model.profileConversationRoute) { _ in
            headerProfileID = nil
            showChannelDetails = false;showChannelBrowser = false;showMembers = false;showThreads = false;showConversationThreads = false;showSavedMessages = false;showReminders = false;showHiddenConversations = false;showPins = false;showLibrary = false;showSearch = false;showHashtags = false
        }
        .onChange(of: model.notificationRoute) { _ in closeLists() }
        .onReceive(model.conversationFocusRequests) { focusComposer() }
        .background(NativeWindowActivity(userActivityChanged: { active in
            model.updateWindowActivity(active, applicationHidden: NSApp.isHidden)
        }) { active in
            windowActive = active; updateReadVisibility()
        })
        .onChange(of: model.selection) { _ in
            headerProfileID = nil
            if let id = model.selection, let section = model.sidebarSections(query: filter).first(where: { $0.channels.contains(where: { $0.id == id }) }) { collapsedSidebar.remove(section.group) }
            showChannelDetails = false; promotingChannel = nil
            showSnippet = false;showPoll = false;showMembers = false; showConversationThreads = false; showSnippet = false;showPoll = false;showPins = false; showLibrary = false; showHashtags = false; showMentions = false; stickerPicker = nil
            composerSelection = NSRange(location: NSNotFound, length: 0)
            atBottom = false; initialScroll = true
            model.updateReadingVisibility(active: false, atBottom: false)
            model.loadSelection()
            focusComposer()
        }
        // Two message boxes can be open, so one shortcut sends the text of the box that has the keyboard.
        .background(Button("") {
            guard NativeComposerText.allowsComposerAction else { return }
            let otherField = (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable == true
            let box = NativeChatPreviewModel.boxToSend(threadIsOpen: threadIsOpen, replyFocused: replyFocused, composerFocused: composerFocused, otherFieldFocused: otherField,
                                                           keyboardWithheld: model.movedByApp || model.threadEndedByItself)
            if box.sends { model.submitMessage(inThread: box.inThread) }
        }.keyboardShortcut(.return, modifiers: .command).disabled(model.isEditingMessage || model.selection == nil).opacity(0).accessibilityHidden(true))
        .background(NativeQuickSwitchKeysView(connected:model.connected,presented:showQuickSwitcher,action:toggleQuickSwitcher).frame(width:1,height:1).accessibilityHidden(true))
        .onChange(of: model.isEditingMessage) { editing in
            if editing { editedInThread = model.isEditingInThread; composerFocused = false }
            else if !editedInThread { focusComposer() }
        }
        .onChange(of: model.threadRoot?.id) { root in
            // Someone else ended the thread: the rest of a half-written reply must not land in the main box.
            if root == nil { replyFocused = false; if signInPresentation == nil, !model.threadEndedByItself { focusComposer() } }
            // One panel at a time, and a thread opened from the pinned messages is shown beside the conversation.
            else { showLibrary = false; showPins = false }
            updateReadVisibility()
        }
        .onChange(of: showLibrary) { shown in
            guard shown, model.threadRoot != nil else { return }
            if model.isEditingMessage { showLibrary = false } else { model.dismissThread() }
        }
        .onChange(of: model.loadingHistory) { _ in updateReadVisibility() }
        .onChange(of: model.holdsReadMarks) { _ in updateReadVisibility() }
        .onChange(of: model.connected) { connected in
            if !connected {
                composerFocused = false; showQuickSwitcher = false; collapsedSidebar = []
                showSnippet = false;showPoll = false;showPins = false; showLibrary = false; showHashtags = false; showMentions = false; stickerPicker = nil
                showThreads = false; showConversationThreads = false; showSavedMessages = false; showSearch = false; showMembers = false; showNewConversation = false
                showNewChannel = false; showEncryptionUnlock = false; showEncryptionManagement = false
            }
        }
        .onChange(of: model.signedInScope) { scope in
            guard let scope, scope != filterScope else { return }
            if filterScope != nil { filter = "" }
            filterScope = scope
        }
        .onChange(of: model.liveStatus) { _ in updateReadVisibility() }
        .onChange(of: model.imageViewerPost?.id) { _ in updateReadVisibility() }
        .onChange(of:model.documentPreviewPost?.id) { _ in updateReadVisibility() }
        .onChange(of:model.documentPreviewIsPresented) { _ in updateReadVisibility() }
        .onChange(of:model.attachmentBatch?.id) { _ in updateReadVisibility() }
        .onChange(of:model.preparingComposerAttachment) { _ in updateReadVisibility() }
    }

    private var conversationPresentations: some View {
        observedChat
        .sheet(isPresented:Binding(get:{ model.pollAttachmentOwner == nil && model.searchDocumentOwner == nil && model.collectionDocumentOwner == nil && model.documentPreviewIsPresented && model.threadRoot == nil && !showSavedMessages && !showPins && !showThreads && !showConversationThreads },set:{ if !$0 && model.pollAttachmentOwner == nil && model.searchDocumentOwner == nil && model.collectionDocumentOwner == nil && model.documentPreviewIsPresented { model.closeDocumentPreview() } }),onDismiss:focusComposer) {
            NativeDocumentPreview(model:model)
        }
        .sheet(isPresented:Binding(get:{ model.presentsAttachmentReview(inThread:false) },set:{ if !$0 { model.dismissAttachmentBatch() } }),onDismiss:focusComposer) {
            if let batch = model.attachmentBatch { NativeAttachmentBatchView(model:model,batch:batch) }
        }
        .sheet(isPresented: Binding(get: { model.pollAttachmentOwner == nil && model.searchImageOwner == nil && model.imageViewerPost != nil && model.threadRoot == nil },
                                   set: { if !$0,model.pollAttachmentOwner == nil,model.searchImageOwner == nil { model.closeImageViewer() } }), onDismiss: focusComposer) {
            NativeImageViewer(model: model)
        }
        .sheet(item:$scheduleEntry,onDismiss:focusComposer) { entry in
            if let channel = model.selection { NativeScheduleComposer(model:model,channelID:channel,entry:entry) }
        }
        .sheet(isPresented:$showScheduledMessages,onDismiss:focusComposer) { if let channel = model.selection { NativeScheduledMessagesView(model:model,channelID:channel) } }
        .modifier(NativePastedSnippetSheet(model: model, inThread: false))
        .sheet(isPresented:$showSnippet,onDismiss:focusComposer) { if let channel = model.selection { NativeSnippetComposer(model:model,channelID:channel) } }
        .sheet(item:$snippetRecovery,onDismiss:focusComposer) { recovery in NativeSnippetComposer(model:model,channelID:recovery.channelID,recovery:recovery) }
        .modifier(NativePollCreationSheet(model: model, isPresented: $showPoll, channelID: model.selection) {
            updateReadVisibility()
            focusComposer()
        })
        .nativeSignInSheet($signInPresentation, onDismiss: { focusComposer(); resumeInterruptedWait() }) { account, warning in
            interruptedWait = false
            signInPresentation = nil
            await model.signIn(using: account, warning: warning)
        }
        .sheet(isPresented:$showPins,onDismiss:focusComposer) {
            if let channel = model.selectedChannel {
                NativeMessageCollection(model: model, channelID: channel.id, collectionPresented: $showPins)
            }
        }
        .sheet(isPresented:$showThreads,onDismiss:focusComposer) {
            NativeThreadsView(model:model).id(model.accountGeneration)
        }
        .sheet(isPresented:$showConversationThreads,onDismiss:focusComposer) {
            NativeThreadsView(model:model,channelID:model.selection ?? 0).id(model.accountGeneration)
        }
        .sheet(isPresented:$showDrivePicker) {NativeDriveFilePicker(model:model,inThread:false)}
        .sheet(isPresented:$showNASPicker,onDismiss:{if let pendingNASSelection {model.stageNASFiles(pendingNASSelection)};pendingNASSelection = nil}) {NativeNASFilePicker(model:model,inThread:false) {pendingNASSelection = $0}}
    }

    private var threadView: NativeThreadView {
        var view = NativeThreadView(appearancePreferences:appearancePreferences,model:model)
        view.besideConversation = true
        view.conversationFocused = composerFocused || searchFocused
        view.presentsDocuments = !showSavedMessages && !showPins && !showThreads && !showConversationThreads
        view.replyFocusChanged = { replyFocused = $0 }
        return view
    }
    @ViewBuilder private var conversationThread:some View {
        if usesNativeVirtualTimeline {
#if DEBUG
            threadView
                .usingNativeVirtualTimeline(fixtureEditors:nativeTableFixtureEditors,automaticallySizesComposer:automaticallySizesComposer)
#else
            threadView.usingNativeMessageViewport()
#endif
        } else { threadView }
    }

    private var accountPresentations: some View {
        conversationPresentations
        .sheet(isPresented:$showApplicationLauncher,onDismiss:focusComposer) {NativeApplicationLauncherView(model:model)}
        .sheet(isPresented:Binding(get:{ alertChannelID != nil },set:{ if !$0 { alertChannelID = nil } }),onDismiss:focusComposer) { if let id = alertChannelID { NativeChannelAlertsView(model:model,channelID:id) } }
        .sheet(isPresented:$model.showDesktopSettings,onDismiss:focusComposer) { NativeDesktopSettingsView(model:model,preferences:.shared,appearancePreferences:appearancePreferences,interfaceLanguagePreferences:interfaceLanguagePreferences) }
        .sheet(isPresented:$showWebhooks,onDismiss:focusComposer) { NativeWebhooksView(model:model) }
        .sheet(isPresented:$showPairedDevices,onDismiss:focusComposer) { NativePairedDevicesView(model:model) }
        .sheet(isPresented:$showProfilePhoto,onDismiss:focusComposer) { NativeProfilePhotoEditor(model:model) }
        .slashCommandSheet(model: model, inThread: false, onDismiss: focusComposer)
        .sheet(isPresented:$showProfileEditor,onDismiss:focusComposer) { NativeProfileEditorView(model:model) }
        .sheet(isPresented:$showManualPresence,onDismiss:focusComposer) { NativeManualPresenceView(model:model) }
        .sheet(isPresented:$showPendingChannelActions,onDismiss:focusComposer) { NativePendingChannelActionsView(model:model) }
        .sheet(item: $promotingChannel, onDismiss: focusComposer) { NativeChannelPromotionView(model: model, channelID: $0.id) }
        .sheet(item:$closingChannel,onDismiss:focusComposer) { NativeChannelCloseView(model:model,channel:$0) }
        .sheet(isPresented:$showChannelDetails,onDismiss:focusComposer) { if let id = model.selection { NativeChannelDetailsView(model:model,channelID:id) } }
        .sheet(isPresented:$showShortcuts,onDismiss:focusComposer) { NativeKeyboardShortcutsView() }
        .sheet(isPresented:$showDownloads,onDismiss:focusComposer) { NativeDownloadsView(model:model) }
        .sheet(isPresented:$showQuickSwitcher,onDismiss:focusComposer) { NativeQuickSwitcherView(model:model) }
        .sheet(isPresented:$showBotBrowser,onDismiss:focusComposer) { NativeBotBrowserView(model:model) }
        .sheet(isPresented:$showChannelBrowser,onDismiss:focusComposer) { NativeChannelBrowserView(model:model) }
        .sheet(isPresented:$showHiddenConversations,onDismiss:focusComposer) { NativeHiddenConversationsView(model:model) }
        .sheet(isPresented:$showReminders,onDismiss:focusComposer) { NativeRemindersView(model:model) }
        .sheet(isPresented:$showSavedMessages,onDismiss:focusComposer) {
            NativeMessageCollection(model:model)
        }
        .sheet(isPresented:$showHashtags,onDismiss:focusComposer) {
            if let channel = model.selectedChannel { NativeHashtagBrowser(model:model,channelID:channel.id) }
        }
        .sheet(isPresented: $showSearch, onDismiss: focusComposer) {
            NativeMessageSearchView(model: model)
        }
        .sheet(isPresented: $showEncryptionUnlock, onDismiss: {
            if forgotEncryptionPassword, model.connected { showEncryptionManagement = true } else { forgotEncryptionPassword = false; focusComposer() }
        }) { NativeEncryptionUnlockView(model: model) { forgotEncryptionPassword = true } }
        // The sheet reads the state it was built with, so the closure must capture it.
        .sheet(isPresented: $showEncryptionManagement, onDismiss: { forgotEncryptionPassword = false; focusComposer() }) { [forgotEncryptionPassword] in
            NativeEncryptionManagementView(model: model, startInReset: forgotEncryptionPassword)
        }
        .sheet(isPresented: $showNewConversation, onDismiss: focusComposer) { NativeNewConversationView(model: model) }
        .sheet(isPresented: $showNewChannel, onDismiss: focusComposer) { NativeCreateChannelView(model: model) }
        .sheet(isPresented: $showMembers, onDismiss: {
            if convertsAfterMembers, let channel = model.selectedChannel, model.canPromoteConversation(channel) { promotingChannel = channel } else { focusComposer() }
            convertsAfterMembers = false
        }) {
            if let channel = model.selectedChannel { NativeConversationMembersView(model: model, channel: channel) { convertsAfterMembers = true }.id(channel.id) }
        }
    }

    var body: some View {
        Group {
            if quitting { Color.clear }
            else { accountPresentations }
        }
        .onAppear {
            model.loadPendingLocationOnAppearance()
            restoreSessionIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for:NativeApplicationQuit.confirmedNotification)) { _ in
            retirePresentationsForQuit()
        }
        .onReceive(NotificationCenter.default.publisher(for:NativeApplicationQuit.cancelledNotification)) { _ in quitting = false }
        .onReceive(model.encryptionSetupRequests) { showEncryptionManagement = true }
        .onReceive(model.menuCommands) { performMenuCommand($0) }
        .onDisappear { signInPresentation = nil; model.previewDidDisappear() }
        .frame(minWidth: 800, minHeight: 560)
        .disabled(model.signingOut)
        .overlay {
            if model.signingOut {
                ZStack {
                    NativeChatColors.canvas.opacity(0.6).contentShape(Rectangle())
                    ProgressView("Signing out…").padding(24).background(NativeChatColors.elevated).clipShape(RoundedRectangle(cornerRadius: 12))
                }.ignoresSafeArea()
            }
        }
        .environment(\.nativeChatStyle, effectiveStyle)
        .preferredColorScheme(effectiveStyle.colorScheme)
    }

    /// Called only after the editor's quit review accepts. Removing the whole
    /// presentation subtree also retires sheets owned by individual message rows.
    /// Enumerating top-level sheet flags cannot cover those nested owners.
    private func retirePresentationsForQuit() {
        interruptedWait = false
        signInPresentation = nil
        pendingNASSelection = nil
        quitting = true
        model.closeDocumentPreview(); model.closeImageViewer(); model.dismissAttachmentBatch()
        model.closeThread(); composerFocused = false
    }

    private var footerStatus: LocalizedStringKey { model.liveStatus == .live ? model.manualPresenceStatus : LocalizedStringKey(connectionStatusLabel) }
    private func toggleEncryptionLock() {
        if model.encryptionUnlocked { NativeSignOutPrompt.lockEncryption(model: model) } else { showEncryptionUnlock = true }
    }
    private func showSignIn() { signInPresentation = NativeSignInPresentation(refused: model.refusedAccount) }

    private func restoreSessionIfNeeded() {
        guard !attemptedRestore else { return }
        attemptedRestore = true
        Task { @MainActor in
            var outcome: NativeConnectOutcome?
            // A hidden start at login may still be restoring or waiting when the window first opens.
            if !model.connected && NativeChatAppConfiguration.automaticallyRestoresSavedSession { outcome = await model.restoreSessionWhenReachable() }
            if model.connected && model.liveStatus == .offline { await model.reconnect() }
            // A manual sign-in that ended the wait already shows its own window.
            if outcome != .superseded && !model.connected && !NativeChatAppConfiguration.developmentUI && signInPresentation == nil { signInPresentation = .init(refused: model.refusedAccount) }
        }
    }

    private func resumeInterruptedWait() {
        guard interruptedWait else { return }
        interruptedWait = false
        Task { await model.resumeWaitingForServer() }
    }

    private func performMenuCommand(_ command: NativeMenuCommand) {
        guard model.canPerform(command) else { return }
        switch command {
        case .newConversation: showNewConversation = true
        case .newChannel: showNewChannel = true
        case .search: showSearch = true
        case .quickSwitcher: if !showQuickSwitcher { toggleQuickSwitcher() }
        case .threads: showThreads = true
        case .savedMessages: showSavedMessages = true
        case .reminders: showReminders = true
        case .shortcuts: showShortcuts = true
        default: model.navigate(command)
        }
    }

    private func toggleQuickSwitcher() {
        if showQuickSwitcher { if !model.quickSwitcherBusy { showQuickSwitcher = false }; return }
        guard model.canPresentQuickSwitcher else { return }
        composerFocused = false; showQuickSwitcher = true
    }
    private var searchResults: [Int64] { model.sidebarSections(query: filter).flatMap(\.channels).map(\.id) }
    private func moveSearchChoice(_ step: Int) {
        guard !filter.isEmpty, let next = NativeSidebarSearch.moved(searchChoice, by: step, in: searchResults) else { return }
        searchChoice = next
        NativeAnnouncement.post(model.channels.first { $0.id == next }.map(model.sidebarLabel))
    }
    private func openSearchChoice() {
        guard !filter.isEmpty, let id = NativeSidebarSearch.highlighted(searchChoice, in: searchResults) else { return }
        model.selectConversation(id)
        // A message that is being edited keeps its conversation open, and the search stays for another try.
        guard model.selection == id else { return }
        filter = ""
    }
    /// False when no message box takes the keyboard from the search field.
    private func leaveSearch() -> Bool {
        guard filter.isEmpty else { filter = ""; return true }
        model.movedByApp = false
        focusComposer()
        return composerFocused
    }
    private func focusComposer() {
        // The reply box keeps the keyboard after a window above it closes.
        if model.threadRoot != nil, replyFocused { return }
        // Somebody typing in a conversation that ended must not go on in another one. A click in its message box ends this.
        if model.movedByApp { composerFocused = false; return }
        composerFocused = model.connected && model.selection.map { model.canRead($0) } == true && model.selectedConversationIsWritable
            && alertChannelID == nil && !showDownloads && !showShortcuts && !model.showDesktopSettings && !showQuickSwitcher && model.imageViewerPost == nil && !model.documentPreviewIsPresented && !showSearch && signInPresentation == nil && !showEncryptionUnlock && !showEncryptionManagement
            && !showSnippet && snippetRecovery == nil && !showPoll && !showNewConversation && !showNewChannel && !showMembers && (!showLibrary || editorTarget.hasKeyboard) && !showSavedMessages && !showThreads && !showPins && model.attachmentBatch == nil
    }

    /// Windows in front of the conversation. One with unsaved text keeps the notification waiting, so it is never closed here.
    private func closeLists() {
        showSearch = false; showThreads = false; showConversationThreads = false; showSavedMessages = false; showReminders = false
        showDownloads = false; showShortcuts = false; showQuickSwitcher = false; showChannelBrowser = false; showBotBrowser = false
        showHiddenConversations = false; showApplicationLauncher = false; showPairedDevices = false
        showProfileEditor = false; showWebhooks = false; showProfilePhoto = false; showManualPresence = false
        showNewConversation = false; showNewChannel = false; showScheduledMessages = false; showPendingChannelActions = false
        showEncryptionUnlock = false; showEncryptionManagement = false
        showChannelDetails = false; showMembers = false; showPins = false; showLibrary = false; showHashtags = false
        model.showDesktopSettings = false
    }
    private func updateReadVisibility() { model.updateReadingVisibility(active: windowActive, atBottom: atBottom) }
}

final class NativeChatPreviewWindowController: NSWindowController, NSWindowDelegate {
    private let model = NativeChatPreviewModel(channelActionJournal:.applicationSupport(), botSubscriptionJournal: .applicationSupport(), conversationStartJournal: .applicationSupport(), downloadPreferences: .standard(), emojiPreferences: .standard(), draftStore: .applicationSupport(), guestJournal: .applicationSupport(), encryptionJournal: .applicationSupport(), archiveDeletionJournal: .applicationSupport(), botActionJournal: .applicationSupport(), slashActionJournal:.applicationSupport(),promotionJournal:.applicationSupport(),forwardJournal:.applicationSupport(),invitationJournal:.applicationSupport(),encryptedCreationJournal:.applicationSupport(),encryptedConversationJournal:.applicationSupport(),webhookActionJournal:.applicationSupport(),scheduleCreationJournal:.applicationSupport(),pollCreationJournal:.applicationSupport(),calendarCreationJournal:.applicationSupport(),lastConversations:.standard)
    private let interfaceZoom = NativeInterfaceZoom(defaults: .standard)
    /// The window in front, such as an archive or a PDF, can fill the screen too.
    private var fullScreenWindow: NSWindow? {
        guard let front = NSApp.keyWindow, front.styleMask.contains(.resizable), front.attachedSheet == nil, front.sheetParent == nil, !(front is NSPanel) else { return nil }
        return front
    }
    var canToggleFullScreen: Bool { fullScreenWindow != nil }
    var isNativeFullScreen: Bool { (fullScreenWindow ?? window)?.styleMask.contains(.fullScreen) == true }
    var canShowSettings: Bool { window?.attachedSheet == nil }
    var canChangeInterfaceZoom: Bool { window != nil && NSApp.keyWindow === window && window?.attachedSheet == nil }
    private var availableZoomSize: CGSize {
        guard let window, let screen = window.screen ?? NSScreen.main else { return CGSize(width: 1600, height: 1120) }
        return window.contentRect(forFrameRect: screen.visibleFrame).size
    }
    func canStepZoom(_ direction: Int) -> Bool { canChangeInterfaceZoom && interfaceZoom.next(direction, maximum: NativeInterfaceZoom.capacity(contentSize: availableZoomSize)) != nil }
    func stepZoom(_ direction: Int) {
        guard canChangeInterfaceZoom, let next = interfaceZoom.next(direction, maximum: NativeInterfaceZoom.capacity(contentSize: availableZoomSize)) else { return }
        interfaceZoom.set(next); fitInterfaceZoom()
    }
    func resetInterfaceZoom() { guard canChangeInterfaceZoom else { return }; interfaceZoom.set(1); fitInterfaceZoom() }
    func toggleNativeFullScreen() { fullScreenWindow?.toggleFullScreen(nil) }
    private func fitInterfaceZoom() {
        guard let window else { return }
        interfaceZoom.fit(contentSize: availableZoomSize)
        let minimum = NativeInterfaceZoom.logicalMinimum
        let content = NSRect(x: 0, y: 0, width: minimum.width * interfaceZoom.effective, height: minimum.height * interfaceZoom.effective)
        window.minSize = window.frameRect(forContentRect: content).size
        guard !window.styleMask.contains(.fullScreen) else { return }
        var frame = window.frame
        let top = frame.maxY
        frame.size.width = max(frame.width, window.minSize.width); frame.size.height = max(frame.height, window.minSize.height)
        frame.origin.y = top - frame.height
        // A window has no screen while its saved display is missing.
        if let screen = window.screen ?? NSScreen.main {
            let bounds = screen.visibleFrame
            frame.size.width = min(frame.width, bounds.width); frame.size.height = min(frame.height, bounds.height)
            frame.origin.x = min(max(frame.minX, bounds.minX), bounds.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, bounds.minY), bounds.maxY - frame.height)
        }
        if frame != window.frame { window.setFrame(frame, display: true) }
    }
    private var downloadProgressObservation: AnyCancellable?
    private var unreadObservation: AnyCancellable?
    /// "Today" and "Yesterday" are written into the timeline.
    private lazy var dayObservation = NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
        .receive(on: RunLoop.main).sink { [weak model] _ in model?.objectWillChange.send() }
    func observeUnread(_ callback: @escaping (Int) -> Void) {
        _ = dayObservation
        unreadObservation = model.$channels.map { [weak model] in ChatSidebarProjection.badgeCount($0, blockedBots: model?.blockedBotIDs ?? []) }.removeDuplicates().sink(receiveValue: callback)
    }
    func makeMenuBarSnooze() -> NativeMenuBarSnooze { .init(model: model) }
    /// Connects without a window, so messages and notifications still arrive.
    func startHidden() {
        Task { [weak self] in
            guard let self else { return }
            var outcome: NativeConnectOutcome?
            let longWait = Task { [weak self] in
                try await Task.sleep(nanoseconds: UInt64(NativeSessionRestore.longestHiddenWait * 1_000_000_000))
                guard let self, model.waitingForServer, window?.isVisible != true else { return }
                showWindow(nil)
            }
            defer { longWait.cancel() }
            if NativeChatAppConfiguration.automaticallyRestoresSavedSession { outcome = await model.restoreSessionWhenReachable() }
            // Staying hidden while signed out would silently miss messages.
            if outcome != .superseded, !model.connected, window?.isVisible != true { showWindow(nil) }
        }
    }
    func showDesktopSettings() {
        guard window?.attachedSheet == nil else { return }
        model.showDesktopSettings = true
    }
    private let windowLog = Logger(subsystem: "com.costwisegroup.synology-chat-native", category: "native-window")
    init(interfaceLanguagePreferences:NativeInterfaceLanguagePreferences? = nil) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = NativeChatAppConfiguration.windowTitle
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = NSColor(NativeChatColors.sidebar)
        window.contentViewController = NSHostingController(rootView: NativeChatZoomRoot(model: model, zoom: interfaceZoom,interfaceLanguagePreferences:interfaceLanguagePreferences))
        window.setContentSize(NSSize(width: 1120, height: 780))
        window.minSize = NSSize(width: 800, height: 580)
        window.isReleasedWhenClosed = false
        NativeWindowFrame.restore(window)
        super.init(window: window)
        shouldCascadeWindows = false
        window.delegate = self
        if NativeChatAppConfiguration.standalone {
            downloadProgressObservation = model.aggregateDownloadProgress.sink { fraction in
                NativeDownloadDockIcon.update(fraction: fraction, on: NSApp.dockTile, icon: NSApp.applicationIconImage)
            }
        }
        fitInterfaceZoom()
        model.prepareNotificationWindow { [weak self] in
            self?.showWindow(nil)
            self?.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
    override func showWindow(_ sender: Any?) {
        windowLog.notice("Native window shown")
        model.updateWindowVisibility(true, applicationActive: NSApp.isActive, applicationHidden: NSApp.isHidden)
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
    }
    func windowDidChangeScreen(_ notification: Notification) { fitInterfaceZoom() }
    func windowWillEnterFullScreen(_ notification: Notification) { interfaceZoom.titleBarHeight = 0 }
    func windowWillExitFullScreen(_ notification: Notification) { interfaceZoom.titleBarHeight = NativeInterfaceZoom.windowTitleBarHeight }
    func windowDidExitFullScreen(_ notification: Notification) { fitInterfaceZoom() }
    func windowDidBecomeKey(_ notification: Notification) { model.updateWindowVisibility(true, applicationActive: NSApp.isActive, applicationHidden: NSApp.isHidden) }
    func windowDidMiniaturize(_ notification: Notification) { model.updateWindowVisibility(false, applicationActive: NSApp.isActive, applicationHidden: NSApp.isHidden) }
    func windowDidDeminiaturize(_ notification: Notification) { model.updateWindowVisibility(true, applicationActive: NSApp.isActive, applicationHidden: NSApp.isHidden) }
    #if DEBUG
    func reviewSyntheticComposerInput(image:Bool) {
        guard NativeChatAppConfiguration.allowsOfficialSessionImport,model.userID == 10,model.selection == 93,
              model.selectedChannel?.type == "anonymous",model.attachmentBatch == nil,
              model.threadRoot == nil || model.threadRoot?.id == 399431958735 else { return }
        let rootID = model.threadRoot?.id
        Task {
            do {
                let members = try await model.conversationMembers(channelID:93)
                guard Set(members.map(\.id)) == Set([Int64(6),Int64(10)]),model.userID == 10,model.selection == 93,model.threadRoot?.id == rootID else { return }
                let scope = rootID == nil ? "root" : "thread"
                let caption = "Native " + (image ? "clipboard image" : "drop files") + " " + scope + " test — Peter."
                let existing = rootID == nil ? model.draft : model.replyDraft
                guard existing.isEmpty || existing == caption else { return }
                @MainActor func findEditor(_ view:NSView) -> NativeComposerText.ComposerTextView? {
                    if let editor = view as? NativeComposerText.ComposerTextView,editor.isEditable { return editor }
                    for child in view.subviews { if let editor = findEditor(child) { return editor } }
                    return nil
                }
                guard let content = (window?.attachedSheet ?? window)?.contentView,let editor = findEditor(content) else { return }
                let board = NSPasteboard(name:.init("native-private-composer-test-"+UUID().uuidString))
                defer { board.clearContents() }
                if image { board.setData(NativeSyntheticClipboardImage.data,forType:.png) }
                else {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-drop-fixture-"+UUID().uuidString)
                    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                    var values:[NSPasteboardItem] = []
                    for letter in ["a","b"] {
                        let file = folder.appendingPathComponent("native-drop-"+scope+"-"+letter+".txt")
                        try Data(("Synthetic native dropped file "+scope+" "+letter+". No private data.\n").utf8).write(to:file)
                        let value = NSPasteboardItem();value.setString(file.absoluteString,forType:.fileURL);values.append(value)
                    }
                    board.writeObjects(values)
                }
                if rootID == nil { model.draft = caption } else { model.replyDraft = caption }
                _ = editor.consumeAttachment(board)
            } catch { model.error = "Could not prepare the synthetic composer input." }
        }
    }
    func stageSyntheticMedia() {
        guard NativeChatAppConfiguration.allowsOfficialSessionImport,model.userID == 10,model.selection == 93,
              model.selectedChannel?.type == "anonymous",model.threadRoot == nil,model.draft.isEmpty,model.attachmentBatch == nil else { return }
        Task {
            do {
                let members = try await model.conversationMembers(channelID:93)
                guard Set(members.map(\.id)) == Set([Int64(6),Int64(10)]) else { return }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-media-fixture-"+UUID().uuidString)
                let files = try await NativeSyntheticMedia.files(in:folder)
                guard model.userID == 10,model.selection == 93,model.threadRoot == nil,model.draft.isEmpty,model.attachmentBatch == nil else { try? FileManager.default.removeItem(at:folder);return }
                model.draft = "Native audio playback test — Peter."
                model.stageAttachments(files,inThread:false)
            } catch { model.error = "Could not prepare synthetic media fixtures." }
        }
    }
    func stageSyntheticAnimatedImage() {
        guard NativeChatAppConfiguration.allowsOfficialSessionImport,model.userID == 10,model.selection == 93,model.selectedChannel?.type == "anonymous",model.threadRoot == nil,model.draft.isEmpty,model.attachmentBatch == nil else {return}
        Task {
            do {
                let members = try await model.conversationMembers(channelID:93)
                guard Set(members.map(\.id)) == Set([Int64(6),Int64(10)]),model.userID == 10,model.selection == 93,model.threadRoot == nil,model.draft.isEmpty,model.attachmentBatch == nil else {return}
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-animated-fixture-"+UUID().uuidString)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                let file = folder.appendingPathComponent("native-animated-viewer.gif")
                try NativeSyntheticAnimatedImage.gif().write(to:file)
                model.draft = "Native animated image viewer test — synthetic colours only."
                model.stageAttachments([file],inThread:false)
            } catch {model.error = "Could not prepare the synthetic animated image."}
        }
    }
    func stageSyntheticDocument() {
        guard NativeChatAppConfiguration.allowsOfficialSessionImport,model.userID == 10,model.selection == 93,
              model.selectedChannel?.type == "anonymous",model.threadRoot == nil,model.draft.isEmpty,model.attachmentBatch == nil else { return }
        Task {
            do {
                let members = try await model.conversationMembers(channelID:93)
                guard Set(members.map(\.id)) == Set([Int64(6),Int64(10)]),model.userID == 10,model.selection == 93,model.threadRoot == nil,model.draft.isEmpty else { return }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("native-document-fixture-"+UUID().uuidString)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                let file = folder.appendingPathComponent("native-document-preview.pdf")
                try NativeSyntheticDocument.data().write(to:file)
                model.draft = "Native PDF preview test — Peter."
                model.stageAttachments([file],inThread:false)
            } catch { model.error = "Could not prepare the synthetic PDF fixture." }
        }
    }
    func stageSyntheticAttachmentBatch() {
        guard NativeChatAppConfiguration.allowsOfficialSessionImport,model.userID == 10,model.selection == 93,
              model.selectedChannel?.type == "anonymous",model.threadRoot == nil || model.threadRoot?.id == 399431958735 else { return }
        let rootID = model.threadRoot?.id
        Task {
            do {
                let members = try await model.conversationMembers(channelID:93)
                guard Set(members.map(\.id)) == Set([Int64(6),Int64(10)]),model.userID == 10,model.selection == 93,model.threadRoot?.id == rootID else { return }
                let scope = rootID == nil ? "root" : (model.threadViewingContext ? "thread-context" : "thread")
                let captionScope = scope.replacingOccurrences(of:"-",with:" ")
                let caption = rootID == nil ? model.draft : model.replyDraft
                guard caption.isEmpty || caption.hasPrefix("Native multi " + captionScope + " test — ") else { return }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("synology-native-multi-fixture-"+UUID().uuidString)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                let files = try ["a","b"].map { letter -> URL in
                    let file = folder.appendingPathComponent("native-multi-"+scope+"-"+letter+".txt")
                    try Data(("Synthetic native multi-file "+scope+" "+letter+" fixture. No private data.\n").utf8).write(to:file)
                    return file
                }
                if caption.isEmpty {
                    if rootID == nil { model.draft = "Native multi root test — first file." }
                    else { model.replyDraft = "Native multi " + captionScope + " test — first file." }
                }
                model.stageAttachments(files,inThread:rootID != nil)
            } catch { model.error = "Could not stage the synthetic attachment fixture." }
        }
    }
    #endif
    func setCompactSize(_ compact: Bool) {
        guard !isNativeFullScreen else { return }
        let size = compact ? NSSize(width: 820, height: 600) : NSSize(width: 1120, height: 780)
        window?.setContentSize(NSSize(width: size.width * interfaceZoom.effective, height: size.height * interfaceZoom.effective))
        fitInterfaceZoom()
    }
    func canPerform(_ command: NativeMenuCommand) -> Bool {
        guard let window, window.attachedSheet == nil, NSApp.keyWindow === window,
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        return model.canPerform(command)
    }
    func perform(_ command: NativeMenuCommand) { if canPerform(command) { model.menuCommands.send(command) } }
    /// The Dock menu opens the chat window itself, so it does not matter which window or app has the keyboard.
    func canPerformFromDock(_ command: NativeMenuCommand) -> Bool { Self.acceptsDockCommand(window) && model.canPerform(command) }
    static func acceptsDockCommand(_ window: NSWindow?) -> Bool {
        guard let window, window.attachedSheet == nil else { return false }
        return (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
    }
    func performFromDock(_ command: NativeMenuCommand) { if canPerformFromDock(command) { model.menuCommands.send(command) } }
    var canRefreshMessages:Bool { model.canRefreshMessages && window?.attachedSheet == nil && window != nil && NSApp.keyWindow === window }
    func refreshMessages() {
        guard canRefreshMessages else { return }
        model.refreshMessages()
    }
    func prepareForTermination() { model.prepareForTermination() }
    func confirmMessageEditExit(_ action:NativeMessageEditExitPrompt.Action)->Bool {
        NativeMessageEditExitPrompt.confirmEditorExit(model:model,action:action)
    }
    func windowShouldClose(_ sender:NSWindow)->Bool {
        guard confirmMessageEditExit(.closeWindow) else { return false }
        return true
    }
    func windowWillClose(_ notification: Notification) {
        model.previewDidDisappear()
        windowLog.notice("Native window closed; background connection retained")
    }
    required init?(coder: NSCoder) { nil }
}

struct NativeNewerMessagesButton: View {
    @ObservedObject var model: NativeChatPreviewModel
    let reader: UUID

    var body: some View {
        let boundary = model.loadingHistory ? nil : model.posts.last?.id
        Button("Load newer messages") {
            Task {
                guard reader == model.historyViewportToken, let boundary, model.posts.last?.id == boundary else { return }
                await model.loadNewer()
            }
        }
        .disabled(boundary == nil)
        .frame(maxWidth: .infinity)
        // The latest-messages button floats over the end of an unread page.
        .padding(.bottom, model.viewingMessageContext ? 0 : 44)
        .task(id: boundary) {
            if let boundary { await model.checkNewerMessages(reader: reader, after: boundary) }
        }
    }
}

struct NativeNotificationLookupStatus: View {
    @ObservedObject var model: NativeChatPreviewModel
    var body: some View {
        if model.notificationLookupFailed {
            HStack {
                Text("Could not check the conversation for this notification.")
                Button("Retry opening message") { _ = model.openPendingNotification() }
                    .disabled(model.liveStatus != .live || model.unfinishedWork != nil)
            }.font(.callout).padding(16)
        } else if model.checkingNotificationConversation {
            ProgressView("Checking notification conversation…").controlSize(.small).padding(16)
        } else if model.notificationAwaitsConnection {
            Text("The message from your notification opens when the connection is back.").font(.callout).padding(16)
        } else if model.notificationAwaitsReader {
            HStack {
                Text("The message from your notification is waiting because you started writing.")
                Button("Open message") { model.openHeldNotification() }
                Button("Dismiss") { model.dismissHeldNotification() }
            }.font(.callout).padding(16)
        } else if model.notificationReplyWaits {
            Text("Your reply is waiting for the connection. If it cannot be sent, it is kept as a draft.").font(.callout).padding(16)
        }
    }
}

/// Only as high as its content, up to a limit. `frame(maxHeight:)` always takes the whole height it is offered.
private struct NativeHeightLimit: Layout {
    let height: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(.init(width: proposal.width, height: min(proposal.height ?? height, height))) ?? .zero
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

private struct NativeRecoveredThreadEditView: View {
    @ObservedObject var model: NativeChatPreviewModel
    let edit: NativeChatPreviewModel.RecoveredThreadEdit
    @State private var confirmingDiscard = false
    @State private var copyFailed = false

    private var recoveredText: some View {
        Text(verbatim: ChatMentions.named(edit.text, names: model.mentionNames)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: edit.explanation)
                .font(.callout.weight(.medium))
            NativeHeightLimit(height: 85) {
                ViewThatFits(in: .vertical) {
                    recoveredText.fixedSize(horizontal: false, vertical: true)
                    ScrollView { recoveredText }
                }
            }
            HStack {
                Button("Copy and close") { copyFailed = !model.copyRecoveredThreadEdit(edit.id) }
                Button("Discard…") { confirmingDiscard = true }
                if copyFailed { Text(edit.isEdit ? "Could not copy the edit." : "Could not copy the text.").foregroundColor(NativeChatColors.muted) }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
        .alert(edit.isEdit ? "Discard this recovered edit?" : "Discard this unsent text?", isPresented: $confirmingDiscard) {
            Button(edit.isEdit ? "Keep edit" : "Keep text", role: .cancel) {}
            Button(edit.isEdit ? "Discard edit" : "Discard text", role: .destructive) { model.discardRecoveredThreadEdit(edit.id) }
        }
    }
}
